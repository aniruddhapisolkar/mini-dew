import AppKit
import DewCore

/// Settings › Profiles (Profiles/ProfilesPreferencesView.swift, in AppKit): a gray note, then the profiles beside every
/// workspace with its profile, two columns of one width 24 pt apart under one line of headers, the two cards one height
/// (the longer list's, down to the page's room, then it scrolls inside); then what a profile keeps apart.
/// A profile's row: its badge (26 pt), name (medium, "Default" chip) over how many workspaces and favorites (caption,
/// gray), up to four of its workspaces' icons and its ⋯ menu (rename, color, use for new workspaces, delete). A double
/// click on the name renames it in place.
///
/// Tooltips: the "Default" chip's ("New workspaces start in this profile") and each workspace icon's name.
@MainActor
final class ProfilesPage: NSView, NSTextFieldDelegate {
  private let app: AppState
  private let env: CommandEnvironment
  private let scroll = NSScrollView()
  private let column = SettingsPage.Flipped()
  private let intro = WrapLabel(wrappingLabelWithString: "")
  private let profilesLabel = Label(labelWithString: "Profiles")
  private let workspacesLabel = Label(labelWithString: "Workspaces")
  private let newProfile = StandardButton()
  private let newIcon = StillLayer()
  private let newLabel = Label(labelWithString: "New Profile")
  private let profilesCard = ScrollingCard()
  private let workspacesCard = ScrollingCard()
  private let notes: [(icon: String, text: String)] = [
    ("person.2.circle", "Separate per profile: cookies, sign-ins, site data, favorites, and extension sign-ins."),
    ("square.on.square", "Shared across profiles: history, saved passwords, and installed extensions."),
  ]
  private var noteLabels: [NSTextField] = []
  private var noteIcons: [CALayer] = []
  private var observation: StateObservation?
  /// The profile being renamed, and its field.
  private var renaming: UUID?
  /// The profile New Profile just made, while its first name is typed: Esc then takes it away again.
  private var creating: UUID?
  private var nameField: NSTextField?

  private var library: BrowserLibrary { app.library }

  init(app: AppState, env: CommandEnvironment) {
    self.app = app
    self.env = env
    super.init(frame: .zero)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = column
    addSubview(scroll)
    intro.font = Settings.subtitleFont
    intro.stringValue = "Workspaces on the same profile share sign-ins. Use another profile for a second account."
    column.addSubview(intro)
    for label in [profilesLabel, workspacesLabel] {
      label.font = Settings.groupLabelFont
      column.addSubview(label)
    }
    newLabel.font = Settings.titleFont
    newProfile.content.addSubview(newLabel)
    newProfile.content.wantsLayer = true
    newIcon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    newProfile.content.layer?.addSublayer(newIcon)
    newProfile.action = { [weak self] in self?.createProfile() }
    newProfile.setAccessibilityLabel("New Profile")
    newProfile.setAccessibilityIdentifier("preferences.profiles.new")
    ViewAnchors.tag(newProfile, "preferences.profiles.new")
    column.addSubview(newProfile)
    column.addSubview(profilesCard)
    column.addSubview(workspacesCard)
    for note in notes {
      let label = WrapLabel(wrappingLabelWithString: note.text)
      label.font = Settings.subtitleFont
      column.addSubview(label)
      noteLabels.append(label)
      let icon = StillLayer()
      icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      column.wantsLayer = true
      column.layer?.addSublayer(icon)
      noteIcons.append(icon)
    }
    observation = StateObservation(read: { [weak self] in self?.readState() }, changed: { [weak self] _ in self?.rebuild() })
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func readState() {
    _ = library.profiles
    _ = library.defaultProfileID
    for ws in library.profileListedWorkspaces {
      _ = ws.displayTitle
      _ = ws.workspaceIcon
      _ = library.profile(of: ws)
    }
    for p in library.profiles { _ = library.favorites(in: FavoriteScope(profileID: p.id)).count }
  }

  // MARK: Rows

  /// The name field is moving to a rebuilt row: its editing ending then isn't the person's (no rename).
  private var movingField = false

  private func rebuild() {
    // A rebuild while the new name is typed (the library changing under it: a new profile's later writes) moves the
    // field to the new row, which ends its editing: that ended the rename at once, and the field went. So the field
    // keeps its keys and its selection here.
    let editor = nameField?.currentEditor() as? NSTextView
    let selection = editor?.selectedRange()
    movingField = editor != nil
    defer { movingField = false }
    let profiles = library.profiles
    profilesCard.setRows(profiles.map { profile in
      let workspaces = library.profileListedWorkspaces(onProfile: profile.id)
      let row = ProfileRow(app: app, profile: profile, workspaces: workspaces, summary: summary(workspaces, profile: profile),
                               isDefault: profile.id == library.defaultProfileID, menu: { [weak self] in self?.menuItems(profile) ?? [] },
                               rename: { [weak self] in self?.startRenaming(profile) })
      if renaming == profile.id { row.showField(field(for: profile)) }
      return row
    })
    // The profile being renamed lost its row (deleted elsewhere): the rename ends with it (`commitRename` on a profile
    // that's gone does nothing). Its editing ended while it moved, which isn't a commit here, so the rename is dropped
    // now rather than left set with no field.
    if let id = renaming, !profiles.contains(where: { $0.id == id }) {
      renaming = nil
      nameField = nil
    }
    workspacesCard.setRows(library.profileListedWorkspaces.map { ProfileWorkspaceRow(app: app, workspace: $0) })
    needsLayout = true
    if editor != nil, let field = nameField, let window = field.window, field.currentEditor() == nil {
      window.makeFirstResponder(field)
      if let selection, let again = field.currentEditor() as? NSTextView { again.setSelectedRange(selection) }
    }
  }

  private func summary(_ workspaces: [Workspace], profile: BrowserProfile) -> String {
    let favorites = library.favorites(in: FavoriteScope(profileID: profile.id)).count
    let w = workspaces.count
    var parts = [workspaces.isEmpty ? "No workspaces" : "\(w) \(w == 1 ? "workspace" : "workspaces")"]
    if favorites > 0 { parts.append("\(favorites) \(favorites == 1 ? "favorite" : "favorites")") }
    return parts.joined(separator: " · ")
  }

  private func menuItems(_ profile: BrowserProfile) -> [DewMenuItem] {
    let actions = app.actions
    let isDefault = profile.id == library.defaultProfileID
    var items: [DewMenuItem] = [
      // Its color first, as a row of dots (the badge's colors), the one now ticked; then the words.
      .swatches("Color", ProfileColor.allCases.map { color in
        .swatch(color.title, color: WorkspaceSettings.ProfileButton.color(color), checked: color == profile.color) {
          actions.setProfileColor(profile.id, to: color)
        }
      }),
      .button("Rename") { [weak self] in self?.startRenaming(profile) },
      .button(isDefault ? "Default for New Workspaces" : "Use for New Workspaces", checked: isDefault, enabled: !isDefault) {
        actions.setDefaultProfile(profile.id)
      },
    ]
    if !profile.isPersonal {
      items += [.divider, .button("Delete Profile", role: .destructive) { [weak self] in self?.confirmDelete(profile) }]
    }
    return items
  }

  // MARK: Renaming

  private func field(for profile: BrowserProfile) -> NSTextField {
    if let nameField { return nameField }
    let field = NSTextField()
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    DewType.track(field, 13, weight: .medium)
    field.placeholderString = "Profile name"
    field.stringValue = profile.name
    field.delegate = self
    AccessibilityFixes.setIdentifier("preferences.profiles.name", on: field)
    nameField = field
    DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
    return field
  }

  private func createProfile() {
    let profile = app.actions.createProfile(name: "New Profile")
    startRenaming(profile)
    creating = profile.id
  }

  private func startRenaming(_ profile: BrowserProfile) {
    commitRename()
    creating = nil
    renaming = profile.id
    nameField = nil
    rebuild()
  }

  private func commitRename() {
    guard let id = renaming else { return }
    let name = nameField?.stringValue ?? ""
    renaming = nil
    nameField = nil
    creating = nil
    app.actions.renameProfile(id, to: name)
    rebuild()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if selector == #selector(NSResponder.insertNewline(_:)) {
      commitRename()
      return true
    }
    // Esc: the old name stays; a profile New Profile has just made goes again (nothing was made, as far as the person
    // is concerned), unless it's in use by then (made the default, or given a workspace or a page while its name was
    // typed): then it stays as it is, as deleting it would move those and asks first.
    if selector == #selector(NSResponder.cancelOperation(_:)) {
      let made = creating.flatMap { $0 == renaming ? $0 : nil }
      renaming = nil
      nameField = nil
      creating = nil
      if let made, !inUse(made) { app.actions.deleteProfile(made) }
      rebuild()
      return true
    }
    return false
  }

  /// Something uses the profile: it's the default for new workspaces, or a workspace's or a page's, open or archived
  /// (a page's stored profile counts while Per-page profiles is off too: deleting the profile clears it).
  private func inUse(_ id: UUID) -> Bool {
    library.defaultProfileID == id || !library.workspaces(onProfile: id).isEmpty
      || library.allTabsIncludingArchived.contains { $0.profileID == id }
  }

  /// Leaving the field keeps what's typed.
  func controlTextDidEndEditing(_ obj: Notification) {
    guard renaming != nil, !movingField else { return }
    commitRename()
  }

  /// Deleting can't be undone: the dialog says where its workspaces go and that its sign-ins are lost, then Settings comes
  /// back.
  private func confirmDelete(_ profile: BrowserProfile) {
    let actions = app.actions
    let target = actions.profileTakingOver(from: profile.id)
    let count = library.workspaces(onProfile: profile.id).filter { !$0.isPrivate }.count
    let moves = count == 0 ? "" : "Its \(count) \(count == 1 ? "workspace" : "workspaces") \(count == 1 ? "moves" : "move") to **\(target.name)**. "
    // Pages on it of their own (Settings › Advanced › Experimental "Per-page profiles") use their workspace's again.
    let pageCount = library.allTabs.filter { library.ownProfileID(of: $0) == profile.id }.count
    let pages = pageCount == 0 ? "" : pageCount == 1 ? "The page set to it uses its workspace's profile again. "
      : "The \(pageCount) pages set to it use their workspace's profile again. "
    let favorites = (library.favorites(in: .profile(profile.id)).isEmpty ? "" : "Its favorites go there too, as many as fit. ") + pages
    let id = profile.id
    let modals = env.modals
    let title = "Delete “\(profile.name)”?"
    let message = "\(moves)\(favorites)You'll be signed out of every site you signed in to in this profile, and its cookies and site data are deleted. This can't be undone."
    // Over Settings, which stays on Profiles (it closed, and both buttons opened it again).
    if let sheets = PreferencesView.sheets(for: env) {
      sheets.ask("deleteProfile", SensitiveOperation(title: title, message: message, icon: .symbol("person.crop.circle.badge.xmark"), buttons: [
        ModalButton(title: "Delete Profile", style: .mildDanger, shortcutEnabled: false) { actions.deleteProfileAsking(id) },
        ModalButton(title: "Cancel", style: .cancelAction) {},
      ]))
      return
    }
    modals.present(.modalAlert(ModalContent(
      title: "Delete “\(profile.name)”?", icon: .symbol("person.crop.circle.badge.xmark"),
      text: "\(moves)\(favorites)You'll be signed out of every site you signed in to in this profile, and its cookies and site data are deleted. This can't be undone.",
      buttons: [
        ModalButton(title: "Delete Profile", style: .mildDanger, shortcutEnabled: false) {
          actions.deleteProfileAsking(id)
          modals.present(.accountPreferences(.profiles))
        },
        ModalButton(title: "Cancel", style: .cancelAction) { modals.present(.accountPreferences(.profiles)) },
      ]), large: false))
  }

  // MARK: Layout

  /// The two columns' gap, and the room under the page's last line.
  private static let columnGap: CGFloat = 24
  private static let bottomRoom: CGFloat = 24

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    scroll.frame = bounds
    let width = bounds.width
    var y: CGFloat = 4
    intro.textColor = Settings.secondaryText
    let ih = ceil(intro.sizeThatFits(NSSize(width: width - 28 + 4, height: .greatestFiniteMagnitude)).height)
    intro.frame = CGRect(x: 14 - 2, y: y, width: width - 28 + 4, height: ih)
    y += ih + 16
    // Two columns of one width, 24 pt apart: the profiles, and every workspace with its profile.
    let columnWidth = floor((width - Self.columnGap) / 2)
    let rightX = width - columnWidth
    // The headers' line: "Profiles" and New Profile (a Settings row button: 24 pt, the pop-ups' fill) over the left,
    // "Workspaces" over the right, every one centered on it.
    newProfile.radius = 6
    newProfile.color = Settings.buttonFill
    newProfile.hoveredColor = Settings.buttonHoverFill
    let nl = newLabel.intrinsicContentSize
    let plus = SymbolImages.image("plus", pointSize: 11, weight: .semibold, color: .labelColor, appearance: appearance, scale: scale)
    let ps = plus?.size ?? .zero
    let bh: CGFloat = 24
    let bw = 10 + ps.width + 4 + nl.width - 4 + 10
    newProfile.frame = CGRect(x: columnWidth - bw, y: y, width: bw, height: bh)
    newIcon.contents = plus?.image
    newIcon.contentsScale = plus?.scale ?? scale
    newIcon.frame = CGRect(x: 10, y: ((bh - ps.height) / 2 * scale).rounded() / scale, width: ps.width, height: ps.height)
    newLabel.textColor = .labelColor
    newLabel.frame = CGRect(x: 10 + ps.width + 4 - 2, y: (bh - nl.height) / 2, width: nl.width, height: nl.height)
    for (label, x) in [(profilesLabel, CGFloat(0)), (workspacesLabel, rightX)] {
      label.textColor = Settings.secondaryText
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: x + 14 - 2, y: y + (bh - ls.height) / 2, width: ls.width, height: ls.height)
    }
    let cardsY = y + bh + 8
    // What a profile keeps apart, under the cards: its icon centered on its line's words, 6 pt before them.
    var lines: [(label: NSTextField, height: CGFloat, textX: CGFloat, icon: SymbolImages.Rendered?)] = []
    for (k, label) in noteLabels.enumerated() {
      let icon = SymbolImages.image(notes[k].icon, pointSize: 12, color: Settings.secondaryText, appearance: appearance, scale: scale)
      let textX: CGFloat = 14 + 16 + 6
      label.textColor = Settings.secondaryText
      let lh = ceil(label.sizeThatFits(NSSize(width: width - textX - 14 + 4, height: .greatestFiniteMagnitude)).height)
      lines.append((label, lh, textX, icon))
    }
    let notesHeight = lines.reduce(0) { $0 + $1.height } + CGFloat(max(0, lines.count - 1)) * 4
    // The two cards at one size: tall enough for the longer list, down to the room the page has (then that list scrolls
    // inside its card), never under 180 pt while a list needs it.
    // A lone workspace is as tall as the profile row beside it, so the two sit centered on each other.
    workspacesCard.loneRowHeight = profilesCard.firstRowHeight(width: columnWidth)
    let needed = max(profilesCard.contentHeight(width: columnWidth), workspacesCard.contentHeight(width: columnWidth))
    let room = bounds.height - cardsY - 16 - notesHeight - Self.bottomRoom
    let cardHeight = ceil(max(min(needed, 180), min(needed, room)))
    profilesCard.frame = CGRect(x: 0, y: cardsY, width: columnWidth, height: cardHeight)
    workspacesCard.frame = CGRect(x: rightX, y: cardsY, width: columnWidth, height: cardHeight)
    y = cardsY + cardHeight + 16
    let line = ceil(Settings.subtitleFont.ascender - Settings.subtitleFont.descender)
    for (k, note) in lines.enumerated() {
      note.label.frame = CGRect(x: note.textX - 2, y: y, width: width - note.textX - 14 + 4, height: note.height)
      if let icon = note.icon {
        noteIcons[k].contents = icon.image
        noteIcons[k].contentsScale = icon.scale
        // In a 16 pt slot, centered on the first line's words.
        noteIcons[k].frame = CGRect(x: 14 + (16 - icon.size.width) / 2, y: y + (line - icon.size.height) / 2, width: icon.size.width,
                                    height: icon.size.height)
      }
      y += note.height + (k + 1 < lines.count ? 4 : 0)
    }
    y += Self.bottomRoom
    column.frame = CGRect(x: 0, y: 0, width: width, height: max(bounds.height, y))
  }
}

/// A Settings card that scrolls inside (`ScrollView { VStack } .frame(height:) .settingsCard()`): its rows with hairlines
/// between them, on the card's 4.5 % fill with its 8 % edge, r10.
@MainActor
final class ScrollingCard: NSView {
  private let scroll = NSScrollView()
  private let column = SettingsPage.Flipped()
  private let edge = StillShapeLayer()
  private var rows: [ListRow] = []
  private var hairlines: [CALayer] = []
  /// A lone row's least height (its contents stay centered in it).
  var loneRowHeight: CGFloat = 0 {
    didSet { if loneRowHeight != oldValue { needsLayout = true } }
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 10
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = column
    column.wantsLayer = true
    addSubview(scroll)
    edge.fillColor = nil
    edge.lineWidth = 1
    edge.zPosition = 10
    layer?.addSublayer(edge)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func setRows(_ new: [ListRow]) {
    for r in rows { r.removeFromSuperview() }
    for h in hairlines { h.removeFromSuperlayer() }
    rows = new
    hairlines = []
    for r in rows { column.addSubview(r) }
    for _ in rows.dropFirst() {
      let line = StillLayer()
      column.layer?.addSublayer(line)
      hairlines.append(line)
    }
    needsLayout = true
  }

  /// Its rows' height with the hairlines between them, at `width`: the card's height with nothing to scroll.
  func contentHeight(width: CGFloat) -> CGFloat {
    rows.reduce(0) { $0 + rowHeight($1, width: width) } + CGFloat(max(0, rows.count - 1))
  }

  /// Its first row's height at `width`, or 0 with none.
  func firstRowHeight(width: CGFloat) -> CGFloat { rows.first.map { rowHeight($0, width: width) } ?? 0 }

  private func rowHeight(_ row: ListRow, width: CGFloat) -> CGFloat {
    rows.count == 1 ? max(row.height(width: width), loneRowHeight) : row.height(width: width)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    layer?.backgroundColor = NSColor.labelColor.opacity(0.045).cgColor(in: appearance)
    edge.frame = bounds
    edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 9.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
    scroll.frame = bounds
    var y: CGFloat = 0
    for (k, row) in rows.enumerated() {
      if k > 0 {
        hairlines[k - 1].frame = CGRect(x: 14, y: y, width: bounds.width - 14, height: 1)
        hairlines[k - 1].backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
        y += 1
      }
      let h = rowHeight(row, width: bounds.width)
      row.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      y += h
    }
    column.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, y))
  }
}

/// A profile's row (see `ProfilesPage`): 14 pt in, 8 above and below.
@MainActor
final class ProfileRow: NSView, ListRow {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  private let app: AppState
  private let profile: BrowserProfile
  private let workspaces: [Workspace]
  private let isDefault: Bool
  private let menuItems: () -> [DewMenuItem]
  private let rename: () -> Void
  private let badge = StillLayer()
  private let initial = Label(labelWithString: "")
  private let name = Label(labelWithString: "")
  private let chip = Label(labelWithString: "Default")
  private let chipFill = StillLayer()
  /// The chip's accent, read while in a window (the page's observation doesn't read the palette; layout reads this).
  private let colorFeed = PaletteFeed()
  private let summary = Label(labelWithString: "")
  private var icons: [CALayer] = []
  /// Each icon's 22 pt box, for its tooltip (`.dewToolTip(ws.displayTitle)`).
  private var iconHosts: [NSView] = []
  private var tips: [ToolTip] = []
  private let more = BasicButton(symbol: "ellipsis.circle.fill", pointSize: 17, color: .secondaryLabelColor, weight: .semibold)
  private var field: NSTextField?
  /// The first four workspaces' icons and their loaded images (an image or site icon), read in `iconObservation`:
  /// layout draws only these, and again once an image loads.
  private var shownIcons: [ShownWorkspaceIcon] = []
  private var iconObservation: StateObservation?

  init(app: AppState, profile: BrowserProfile, workspaces: [Workspace], summary: String, isDefault: Bool, menu: @escaping () -> [DewMenuItem],
       rename: @escaping () -> Void) {
    self.app = app
    self.profile = profile
    self.workspaces = workspaces
    self.isDefault = isDefault
    self.menuItems = menu
    self.rename = rename
    super.init(frame: .zero)
    wantsLayer = true
    badge.cornerRadius = 13
    layer?.addSublayer(badge)
    initial.font = NSFont(descriptor: DewType.font(26 * 0.55, weight: .semibold).fontDescriptor.withDesign(.rounded)!, size: 26 * 0.55)
    initial.stringValue = profile.initial
    initial.alignment = .center
    addSubview(initial)
    DewType.track(name, 13, weight: .medium)
    name.stringValue = profile.name
    name.lineBreakMode = .byTruncatingTail
    addSubview(name)
    DewType.track(chip, NSFont.smallSystemFontSize - 1, weight: .medium)
    chip.isHidden = !isDefault
    chipFill.isHidden = !isDefault
    layer?.addSublayer(chipFill)
    addSubview(chip)
    DewType.track(self.summary, 11)
    self.summary.stringValue = summary
    self.summary.lineBreakMode = .byTruncatingTail
    addSubview(self.summary)
    for _ in workspaces.prefix(4) {
      let icon = StillLayer()
      icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(icon)
      icons.append(icon)
    }
    for ws in workspaces.prefix(4) {
      let host = NSView()
      addSubview(host)
      iconHosts.append(host)
      let title = ws.displayTitle
      tips.append(ToolTip(on: host, app: app, text: { title }))
    }
    tips.append(ToolTip(on: chip, app: app, text: { "New workspaces start in this profile" }))
    more.action = { [weak self] in
      guard let self else { return }
      Menus.menu(self.menuItems()).popUp(positioning: nil, at: CGPoint(x: 0, y: self.more.bounds.maxY + 2), in: self.more)
    }
    more.opensMenu { [weak self] in self?.menuItems() ?? [] }
    more.setAccessibilityLabel("\(profile.name) options")
    more.setAccessibilityIdentifier("preferences.profiles.menu.\(profile.name)")
    ViewAnchors.tag(more, "preferences.profiles.menu.\(profile.name)")
    addSubview(more)
    ViewAnchors.tag(self, "preferences.profiles.row.\(profile.name)")
    iconObservation = StateObservation(value: { [weak self] in self?.readIcons() ?? [] }, changed: { [weak self] _ in
      guard let self else { return }
      self.shownIcons = self.readIcons()
      self.needsLayout = true
    })
    shownIcons = readIcons()
  }

  private func readIcons() -> [ShownWorkspaceIcon] { workspaces.prefix(4).map { ShownWorkspaceIcon($0) } }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    colorFeed.follow(self, app: app)
  }

  /// Renaming: the field in the name's place.
  func showField(_ field: NSTextField) {
    self.field = field
    name.isHidden = true
    chip.isHidden = true
    chipFill.isHidden = true
    addSubview(field)
  }

  func height(width: CGFloat) -> CGFloat {
    let text = ceil(name.intrinsicContentSize.height) + 2 + ceil(summary.intrinsicContentSize.height)
    return max(26, 22, text) + 16
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let color = WorkspaceSettings.ProfileButton.color(profile.color)
    badge.backgroundColor = color.cgColor(in: appearance)
    badge.frame = CGRect(x: 14, y: (bounds.height - 26) / 2, width: 26, height: 26)
    initial.textColor = NSColor.white.readable(on: color)
    let iss = initial.intrinsicContentSize
    initial.frame = CGRect(x: badge.frame.midX - iss.width / 2, y: badge.frame.midY - iss.height / 2, width: iss.width, height: iss.height)
    // From the end: ⋯ (22 pt), then the icons (22 pt each, 4 pt over one another), 10 pt apart.
    var end = bounds.width - 14
    more.frame = CGRect(x: end - 22, y: (bounds.height - 22) / 2, width: 22, height: 22)
    end = more.frame.minX - 10
    if !icons.isEmpty {
      let n = CGFloat(icons.count)
      let iconsWidth = n * 22 - (n - 1) * 4
      var x = end - iconsWidth
      for (k, shown) in shownIcons.prefix(icons.count).enumerated() {
        if let drawn = WorkspaceIconImage.draw(shown.icon, glyph: shown.glyph, loaded: shown.loaded, color: nil, fontSize: 12, weight: .regular, box: 18,
                                              imageCornerRadius: 4, maxGlyphWidth: nil, appearance: appearance, scale: scale) {
          icons[k].contents = drawn.image
          icons[k].contentsScale = scale
          icons[k].frame = drawn.frame.offsetBy(dx: x + 2, dy: (bounds.height - 18) / 2)
        }
        iconHosts[k].frame = CGRect(x: x, y: (bounds.height - 22) / 2, width: 22, height: 22)
        x += 22 - 4
      }
      end -= iconsWidth + 10
    }
    let lead = badge.frame.maxX + 10
    let ns = name.intrinsicContentSize
    let ss = summary.intrinsicContentSize
    let top = (bounds.height - ns.height - 2 - ss.height) / 2
    let textWidth = max(0, end - lead)
    let chipWidth: CGFloat = isDefault ? chip.intrinsicContentSize.width - 4 + 12 + 6 : 0
    name.textColor = .labelColor
    name.frame = CGRect(x: lead - 2, y: top, width: min(ns.width, max(0, textWidth - chipWidth + 4)), height: ns.height)
    if isDefault, !chip.isHidden {
      let cs = chip.intrinsicContentSize
      let fill = CGRect(x: name.frame.maxX - 2 + 6, y: top + (ns.height - cs.height - 2) / 2, width: cs.width - 4 + 12, height: cs.height + 2)
      chipFill.frame = fill
      chipFill.cornerRadius = fill.height / 2
      chipFill.backgroundColor = colorFeed.colors.accent.opacity(0.15).cgColor(in: appearance)
      chip.textColor = colorFeed.colors.accent
      chip.frame = CGRect(x: fill.minX + 6 - 2, y: fill.minY + 1, width: cs.width, height: cs.height)
    }
    if let field {
      let fh = field.intrinsicContentSize.height
      field.frame = CGRect(x: lead - 2, y: top + (ns.height - fh) / 2, width: textWidth + 4, height: fh)
    }
    summary.textColor = .secondaryLabelColor
    summary.frame = CGRect(x: lead - 2, y: top + ns.height + 2, width: min(ss.width, textWidth + 4), height: ss.height)
  }

  // Pointer action: profile-double-click
  override func mouseDown(with event: NSEvent) {
    // Pointer action: profile-double-click
    guard event.clickCount == 2, field == nil, name.frame.insetBy(dx: -2, dy: -2).contains(convert(event.locationInWindow, from: nil)) else { return }
    rename()
  }
}

/// A workspace and its profile (`workspaceRow`): its icon (13 pt in 18, r4) in 20 pt, its name, and the profile's menu
/// (`ProfilePickerMenu`) at the end; 14 pt in, 6 above and below.
@MainActor
final class ProfileWorkspaceRow: NSView, ListRow {
  private let app: AppState
  private let workspace: Workspace
  private let icon = StillLayer()
  private let title = Label(labelWithString: "")
  private let picker = WorkspaceSettings.ProfileButton()
  /// The workspace's profile when the row was made (the page makes its rows again when it changes): layout shows this.
  private let profile: BrowserProfile
  /// The workspace's icon and its loaded image, read in `iconObservation`: layout draws only these.
  private var shownIcon: ShownWorkspaceIcon
  private var iconObservation: StateObservation?

  init(app: AppState, workspace: Workspace) {
    self.app = app
    self.workspace = workspace
    profile = app.library.profile(of: workspace)
    shownIcon = ShownWorkspaceIcon(workspace)
    super.init(frame: .zero)
    wantsLayer = true
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(title, 13)
    title.stringValue = workspace.displayTitle
    title.lineBreakMode = .byTruncatingTail
    addSubview(title)
    picker.action = { [weak self] in self?.openMenu() }
    picker.opensMenu { [weak self] in self?.menuItems ?? [] }
    picker.setAccessibilityIdentifier("profilePicker.\(workspace.id.uuidString)")
    ViewAnchors.tag(picker, "profilePicker.\(workspace.id.uuidString)")
    addSubview(picker)
    ViewAnchors.tag(self, "preferences.profiles.workspace.\(workspace.displayTitle)")
    iconObservation = StateObservation(value: { [weak workspace] in workspace.map { ShownWorkspaceIcon($0) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.shownIcon = ShownWorkspaceIcon(self.workspace)
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { max(20, picker.fittingSize.height, ceil(title.intrinsicContentSize.height)) + 12 }

  private func openMenu() {
    Menus.menu(menuItems).popUp(positioning: nil, at: CGPoint(x: 0, y: picker.bounds.maxY + 2), in: picker)
  }

  private var menuItems: [DewMenuItem] {
    let current = app.library.profile(of: workspace)
    var items: [DewMenuItem] = app.library.profiles.map { profile in
      .button(profile.name, checked: profile.id == current.id) { [weak self] in
        guard let self else { return }
        self.app.actions.setProfileAsking(profile.id, for: self.workspace)
      }
    }
    items += [.divider, .button("New Profile") { [weak self] in
      guard let self else { return }
      self.app.actions.createProfile(for: self.workspace)
    }]
    return items
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    if let drawn = WorkspaceIconImage.draw(shownIcon.icon, glyph: shownIcon.glyph, loaded: shownIcon.loaded, color: nil, fontSize: 13, weight: .regular, box: 18,
                                          imageCornerRadius: 4, maxGlyphWidth: nil, appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: 14 + 1, dy: (bounds.height - 18) / 2)
    }
    picker.show(profile, appearance: appearance, scale: scale)
    let ps = picker.fittingSize
    picker.frame = CGRect(x: bounds.width - 14 - ps.width, y: (bounds.height - ps.height) / 2, width: ps.width, height: ps.height)
    title.textColor = .labelColor
    let ts = title.intrinsicContentSize
    let x: CGFloat = 14 + 20 + 8
    title.frame = CGRect(x: x - 2, y: (bounds.height - ts.height) / 2, width: min(ts.width, max(0, picker.frame.minX - 8 - x + 4)), height: ts.height)
  }
}

/// A workspace's icon as a row draws it: the icon and, for an image or site icon, its image once loaded
/// (`WorkspaceIconImage.loadedImage`), read together in the row's observation (`WorkspaceIconImage.draw(_:loaded:…)`).
struct ShownWorkspaceIcon: Equatable {
  let icon: WorkspaceIcon
  /// Dew's own workspaces' tile glyph, drawn in the icon's place (`SpecialWorkspaceGlyph`).
  let glyph: SpecialWorkspaceGlyph?
  let loaded: NSImage?

  @MainActor init(_ workspace: Workspace) {
    icon = workspace.workspaceIcon
    glyph = SpecialWorkspaceGlyph.glyph(for: workspace)
    loaded = WorkspaceIconImage.loadedImage(icon)
  }
}
