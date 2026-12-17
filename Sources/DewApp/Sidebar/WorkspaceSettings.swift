import AppKit
import DewCore

/// The workspace settings' popover (Rows/WorkspaceViews.swift's `WorkspaceSettingsPopover`, in AppKit), beside the
/// workspace's title (its arrow at the pill), 310 pt, 15 pt in, on the theme's background at the frame's glass fill: the
/// icon (a 35 pt button, the primary at 8 % hovered or while its picker is open), the name field (title 3 medium, on the
/// background a step lighter, r10) with Save / Cancel / Surprise me / Delete once there's something to do; then
/// "Preferences": the profile (a menu of the profiles, New Profile…, Manage Profiles…), Incognito and the workspace's
/// own colors (Theme: the app theme it follows or the colors' names, over tiles: App, three colors, ••• for the picker).
/// Return saves (or
/// runs the button), Esc reverts and closes (deleting a workspace that was never named); closing it keeps a typed name.
///
/// The icon button opens the emoji and icon picker over the settings (`IconPicker`), the popover growing for it at
/// once while the two cross-fade (0.15 s ease).
///
/// Not built yet: the extensions' settings (`Stub`).
@MainActor
final class WorkspaceSettings: NSView, NSTextFieldDelegate {
  private let app: AppState
  let workspace: Workspace
  private let iconButton = FocusableButton()
  private let iconLayer = StillLayer()
  private let nameBox = StillLayer()
  private let field: SidebarNSTextField
  private let action = RenameButton()
  private let preferences = Label(labelWithString: "Preferences")
  private let profileLabel = Label(labelWithString: "Profile")
  private let profileHelp = HelpIcon()
  private let profileButton = ProfileButton()
  private let incognitoLabel = Label(labelWithString: "Incognito")
  private let incognitoHelp = HelpIcon()
  private let incognito = NSSwitch()
  private let themeLabel = Label(labelWithString: "Theme")
  private let themeHelp = HelpIcon()
  /// The workspace's colors in words (`Workspace.theme`): the app theme it follows ("Magic"), or their names ("Lilac",
  /// "Teal and pink").
  private let themeValue = Label(labelWithString: "Default")
  private let themeStrip: ThemeStrip
  /// The switch at 80 % (`scaleEffect(0.8, anchor: .trailing)`): laid out at its full size, drawn smaller toward its
  /// trailing edge (an NSSwitch draws its own size whatever its frame).
  private let incognitoBox = NSView()
  private var tips: [ToolTip] = []
  /// The icon picker, laid over the settings while it's open.
  private var picker: IconPicker?
  /// The name being typed, kept on the workspace too (`WorkspaceLiveState.typedTitle`): a click outside reads it
  /// (`closedByClickOutside`). Layout reads this stored copy, never the observable one.
  private var newTitle: String { didSet { workspace.liveState.typedTitle = newTitle } }
  private var observation: StateObservation?
  /// Told after the settings took a change of what they show (their `fittingSize` may have changed with it): the
  /// presenter sizes the popover to it. The title's own observation asks the presenter too, but it can run before this
  /// one has taken the change (both see the same write, in no set order): the popover then kept the settings' size
  /// under the icon picker, and the 🚀 cell sat below it (6 of 7 runs).
  var fittingSizeChanged: (() -> Void)?
  static let width: CGFloat = 310

  /// What the settings show (WorkspaceSettingsPopover's inputs), read in its observation: `layout()` and the size read
  /// only this.
  private struct Shown: Equatable {
    var isPrivate = false
    /// The tour's Playground: never incognito, and stays on Personal (`BrowserActions.editWorkspace`).
    var playground = false
    var builtIn = false
    var icon: WorkspaceIcon?
    var title: String?
    /// The icon's picture once it has loaded (a site icon, an image).
    var loaded: NSImage?
    var editing: WorkspaceLiveState.EditingAttribute?
    var profile: BrowserProfile?
    var hasPages = false
    /// Its own colors (`Workspace.theme`); nil: the app's theme.
    var theme: CustomTheme?
    /// The app's theme, which it follows without colors of its own: the Theme row names it.
    var appTheme = ColorSchemeSetting.magic
    var accent = NSColor.clear
    var background = NSColor.clear
    /// The name being typed (`WorkspaceLiveState.typedTitle`): the field follows it, so a write from elsewhere shows in
    /// the field.
    var typedTitle = ""

    init() {}

    @MainActor init(_ view: WorkspaceSettings) {
      let workspace = view.workspace, app = view.app
      isPrivate = workspace.isPrivate
      playground = workspace.isPlayground
      builtIn = workspace.isBuiltIn
      icon = workspace.workspaceIcon
      loaded = WorkspaceIconImage.loadedImage(workspace.workspaceIcon)
      title = workspace.title
      editing = workspace.liveState.editingAttribute
      profile = app.library.profile(of: workspace)
      hasPages = !workspace.tabs.isEmpty
      theme = workspace.theme
      appTheme = app.preferences.colorScheme
      accent = app.palette.accent
      background = app.palette.background
      typedTitle = workspace.liveState.typedTitle
    }
  }

  private var shown = Shown()
  /// The icon as last drawn, and what from: drawn again only when one of them changed.
  private var drawnIcon: (key: IconKey, drawn: WorkspaceIconImage.Drawn)?
  private struct IconKey: Equatable {
    var icon: WorkspaceIcon
    var loaded: NSImage?
    var appearance: NSAppearance.Name
    var scale: CGFloat
  }

  init(app: AppState, workspace: Workspace) {
    self.app = app
    self.workspace = workspace
    // The typed name starts as the workspace's title, or as the name typed before its colors' picker took the naming
    // over (`WorkspaceLiveState.resumeNaming`). Set on the workspace too: didSet doesn't run in init.
    let resumedTitle = workspace.liveState.takeResumedTitle()
    let startTitle = resumedTitle ?? workspace.title ?? ""
    newTitle = startTitle
    workspace.liveState.typedTitle = startTitle
    // title3 (15 pt), at the person's Text size.
    field = SidebarNSTextField(fieldSize: 15, weight: .medium, autoFocus: workspace.liveState.editingAttribute == .title,
                               accent: app.palette.accent)
    themeStrip = ThemeStrip(app: app, workspace: workspace)
    super.init(frame: .zero)
    wantsLayer = true
    iconButton.radius = 10
    iconButton.hoveredColor = NSColor.labelColor.opacity(0.08)
    iconButton.pressedColor = NSColor.labelColor.opacity(0.05)
    iconButton.scaleAmount = 0.97
    iconButton.content.layer?.addSublayer(iconLayer)
    iconButton.action = { [weak self] in
      guard let self else { return }
      let editing = self.workspace.liveState.editingAttribute
      self.workspace.liveState.editingAttribute = editing == .icon ? .settings : .icon
    }
    iconButton.setAccessibilityIdentifier("workspaceTitle.icon")
    iconButton.setAccessibilityLabel("Change icon")
    ViewAnchors.tag(iconButton, "workspaceSettings.icon")
    addSubview(iconButton)
    nameBox.cornerRadius = 10
    nameBox.cornerCurve = .continuous
    layer?.addSublayer(nameBox)
    // `focusOnDemand` (without autoFocus): focus only from a click in the field or Tab, not because the popover opening
    // picked its first field (that selected the name on every open).
    field.focusOnDemand = workspace.liveState.editingAttribute != .title
    // Back from the picker: the caret after the name typed so far, to go on typing it.
    field.focusesAtEnd = resumedTitle != nil
    field.drawsBackground = false
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.placeholderString = "Enter title"
    // Kerned 0.1: the name as kerned text the field keeps while typing.
    field.allowsEditingTextAttributes = true
    setField(newTitle)
    field.delegate = self
    AccessibilityFixes.setIdentifier("workspaceTitle.rename", on: field)
    ViewAnchors.tag(field, "workspaceSettings.name")
    addSubview(field)
    action.action = { [weak self] in self?.mainAction() }
    addSubview(action)
    DewType.track(preferences, 11, weight: .medium)  // subheadline
    preferences.textColor = .secondaryLabelColor
    for label in [profileLabel, incognitoLabel, themeLabel] { DewType.track(label, 13, weight: .medium) }
    incognitoBox.wantsLayer = true
    incognitoBox.addSubview(incognito)
    DewType.track(themeValue, 13)
    themeValue.textColor = .secondaryLabelColor
    themeValue.lineBreakMode = .byTruncatingTail
    for view in [preferences, profileLabel, profileHelp, profileButton, incognitoLabel, incognitoHelp, incognitoBox,
                 themeLabel, themeHelp, themeValue, themeStrip] as [NSView] { addSubview(view) }
    ViewAnchors.tag(themeLabel, "workspaceSettings.theme")
    profileButton.action = { [weak self] in self?.openProfiles() }
    profileButton.opensMenu { [weak self] in self?.profileItems ?? [] }
    ViewAnchors.tag(profileButton, "profilePicker.\(workspace.id.uuidString)")
    profileButton.setAccessibilityIdentifier("profilePicker.\(workspace.id.uuidString)")
    ViewAnchors.tag(profileLabel, "workspaceSettings.profile")
    incognito.target = self
    incognito.action = #selector(toggleIncognito)
    tips = [
      ToolTip(on: iconButton, app: app) { [DewToolTip("Change icon")] },  // rows: no VoiceOver help
      ToolTip(on: profileHelp, app: app, text: { [weak workspace] in
        workspace?.isPrivate == true ? WorkspaceProfileTexts.profileWhileIncognitoHint : WorkspaceProfileTexts.profileHint
      }, kind: .info),
      ToolTip(on: incognitoHelp, app: app, text: { WorkspaceProfileTexts.incognitoHint }, kind: .info),
      ToolTip(on: themeHelp, app: app, text: { [weak workspace] in
        workspace?.isPrivate == true ? WorkspaceProfileTexts.themeWhileIncognitoHint : WorkspaceProfileTexts.themeHint
      }, kind: .info),
    ]
    // A new Text size: the kerned name again at its new font, the popover at its new height.
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.setField(self.field.stringValue)
      self.needsLayout = true
      self.fittingSizeChanged?()
    }
    shown = Shown(self)
    observation = StateObservation(value: { [weak self] in self.map { Shown($0) } ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = Shown(self)
      // A name written elsewhere (`typedTitle`) shows in the field.
      if self.shown.typedTitle != self.newTitle {
        self.newTitle = self.shown.typedTitle
        self.setField(self.newTitle)
      }
      self.update()
      self.fittingSizeChanged?()
    })
    update()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    update()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The icon button with keyboard navigation on: a key view, the system's focus ring round its bounds as a plain
  /// rectangle (the style's 10 pt radius rounds only its background; measured 20 Nov: rounded corners were
  /// ~60 px off a capture), Space presses it. It takes the focus as the popover opens, so it has the ring then
  /// (19 Nov: the test Macs have keyboard navigation on, and Workspace Settings showed the ring round the icon in
  /// every capture).
  final class FocusableButton: StandardButton {
    override var acceptsFirstResponder: Bool { FullKeyboardAccess.shared.isOn && isEnabled }
    override var canBecomeKeyView: Bool { FullKeyboardAccess.shared.isOn && isEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(rect: bounds).fill() }
    override func keyDown(with event: NSEvent) {
      if event.modifierFlags.intersection([.command, .option, .control]).isEmpty, event.isSpaceKey {
        action?()
        return
      }
      super.keyDown(with: event)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // As it opens, the first key view (the icon button) takes the focus, unless the name is being typed
    // (`editing == .title` gives the field the keyboard).
    guard window != nil else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, let window = self.window, FullKeyboardAccess.shared.isOn, self.editing != .title,
            window.firstResponder === window || window.firstResponder == nil else { return }
      window.makeFirstResponder(self.iconButton)
    }
  }

  private var editing: WorkspaceLiveState.EditingAttribute? { shown.editing }
  private var showCancel: Bool { newTitle.trimmingCharacters(in: .whitespaces).isEmpty }
  private var showSurpriseMe: Bool { showCancel && shown.title?.trimmingCharacters(in: .whitespaces).isEmpty != false }
  private var showDelete: Bool { showCancel && !showSurpriseMe && !shown.hasPages }
  private var showsAction: Bool { newTitle != (shown.title ?? "") || showSurpriseMe }

  /// The workspace's extensions after Incognito (`ExtensionsSettingsSlot`), 12 pt below it.
  private lazy var extensionsSection: PinnedExtensionsSection? = ExtensionShellSlots.settingsSection(app: app, workspace: workspace).map { section in
    addSubview(section)
    return section
  }
  private var extensionsHeight: CGFloat {
    guard let extensionsSection else { return 0 }
    let h = extensionsSection.height(width: Self.width - 30)
    return h > 0 ? 12 + h : 0
  }

  /// A column, 12 pt apart: "Preferences" at its text's height, each row as tall as its tallest part (the label, the
  /// 16 pt "?", the menu or the switch at its full size).
  private var preferencesHeight: CGFloat { ceil(preferences.intrinsicContentSize.height) }
  private var profileRowHeight: CGFloat { max(ceil(profileLabel.intrinsicContentSize.height), 16, ceil(profileButton.fittingSize.height)) }
  private var incognitoRowHeight: CGFloat { max(ceil(incognitoLabel.intrinsicContentSize.height), 16, ceil(incognito.intrinsicContentSize.height)) }
  /// The Theme row: not in the tour's Playground, which stays on the app's theme (`WorkspaceTheme.allows`).
  private var showsThemeRow: Bool { !shown.builtIn }
  /// 12 above, the label's line, 8, the strip.
  private var themeRowHeight: CGFloat {
    showsThemeRow ? 12 + themeLineHeight + 8 + ThemeStrip.height : 0
  }
  private var themeLineHeight: CGFloat { max(ceil(themeLabel.intrinsicContentSize.height), 16, ceil(themeValue.intrinsicContentSize.height)) }
  private var settingsHeight: CGFloat {
    preferencesHeight + 12 + profileRowHeight + 12 + incognitoRowHeight + themeRowHeight + extensionsHeight
  }

  override var fittingSize: NSSize {
    let iconPicker = editing == .icon
    return NSSize(width: Self.width, height: 15 + RowSize.workspaceTitle + 12 + (iconPicker ? max(settingsHeight, 220) : settingsHeight) + 15)
  }

  /// The settings ↔ icon picker swap's curve: `.animationWrapper(.easeInOut(duration: 0.15), value: showsIconPicker)`, once
  /// the popover is on screen (it opens with the picker already shown at once).
  private var swapMotion: Animation? { window == nil ? nil : AnimationPolicy.app(.easeInOut(duration: 0.15)) }
  /// Whether the picker was over the settings at the last layout (their fade runs when it changes).
  private var laidOutPicker: Bool?

  /// A view's alpha to `alpha`: the model at once, and on `motion` an additive fade of its layer from where it was
  /// (`alphaValue` stays the view's truth for the dimmed rows and the disabled profile button).
  private static func fade(_ view: NSView, to alpha: CGFloat, motion: Animation?) {
    let old = view.alphaValue
    guard old != alpha else { return }
    view.alphaValue = alpha
    guard let motion, let layer = view.layer, let fade = motion.caAnimation(keyPath: "opacity", in: layer) as? CABasicAnimation else { return }
    fade.fromValue = Float(old - alpha)
    fade.toValue = Float(0)
    fade.isAdditive = true
    LayerMotion.startsShown(fade)
    layer.add(fade, forKey: "dew.swap.opacity")
  }

  private func update() {
    if editing == .icon, picker == nil {
      let view = IconPicker(app: app, sections: true, hasDefault: false, width: Self.width - 30, selected: { [weak workspace] in workspace?.icon },
                                onPick: { [weak self] icon in
                                  guard let self, let icon else { return }
                                  self.app.actions.editWorkspace(self.workspace, icon: icon, iconURL: .some(nil))
                                })
      let ws = workspace
      view.customImage = { [weak app] url in app?.storeWorkspaceIcon(from: url, for: ws) }
      view.customLink = { [weak app] url in
        let isImage = ["png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "ico"].contains(url.pathExtension.lowercased())
        app?.actions.editWorkspace(ws, iconURL: .some(isImage ? url : FaviconLoader.faviconURL(forSite: url)))
      }
      addSubview(view)
      picker = view
      // The overlay's default insertion (`.opacity`) on the swap's 0.15 s ease; at once as the popover first shows with it.
      if let motion = swapMotion, let layer = view.layer {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        LayerMotion.set(layer, "opacity", to: 1, animation: motion)
      }
    } else if editing != .icon, let view = picker {
      picker = nil
      // Its removal (`.opacity`): it fades where it was, taking no clicks and gone to accessibility, then goes.
      if let motion = swapMotion, let layer = view.layer {
        view.leaving = true
        LayerMotion.set(layer, "opacity", to: 0, animation: motion)
        DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak view] in view?.removeFromSuperview() }
      } else {
        view.removeFromSuperview()
      }
    }
    _ = extensionsSection
    incognito.state = shown.isPrivate ? .on : .off
    Accent.apply(shown.accent, to: incognito)  // `.tint(palette.accent)`
    // The profile's button (its badge, name and ⇕), set here, not in layout.
    if let profile = shown.profile {
      profileButton.show(profile, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
    }
    profileButton.isEnabledButton = !shown.isPrivate && !shown.playground
    incognito.isEnabled = !shown.playground
    // Incognito keeps Ink glass: the row stays, dimmed and taking no click, as Profile's does.
    themeValue.stringValue = shown.theme?.colorNames ?? shown.appTheme.title
    themeStrip.show(shown.theme, appTheme: shown.appTheme, enabled: !shown.isPrivate)
    for view in [themeLabel, themeHelp, themeValue, themeStrip] as [NSView] { view.isHidden = !showsThemeRow }
    field.focusOnDemand = editing != .title
    if editing == .title, window?.firstResponder !== field.currentEditor() { window?.makeFirstResponder(field) }
    needsLayout = true
  }

  /// Its pages with unsaved changes ask first: the switch shows the change once they may be left (Stay keeps it).
  @objc private func toggleIncognito() {
    let on = incognito.state == .on
    incognito.state = shown.isPrivate ? .on : .off
    app.actions.setPrivateAsking(on, for: workspace)
  }

  private func openProfiles() {
    Menus.menu(profileItems).popUp(positioning: nil, at: CGPoint(x: 0, y: profileButton.bounds.maxY + 2), in: profileButton)
  }

  private var profileItems: [DewMenuItem] {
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
    }, .button("Manage Profiles") { [weak self] in
      guard let self else { return }
      self.workspace.liveState.editingAttribute = nil
      self.app.commandSystem?.env.modals.present(.accountPreferences(.profiles))
    }]
    return items
  }

  /// The field's text: kerned 0.1, in its font, in the label color.
  private func setField(_ value: String) {
    let font = field.font ?? DewType.font(15, weight: .medium)
    field.attributedStringValue = NSAttributedString(string: value, attributes: [.kern: 0.1, .font: font, .foregroundColor: NSColor.labelColor])
  }

  func controlTextDidBeginEditing(_ notification: Notification) { field.configureEditor() }
  func controlTextDidChange(_ notification: Notification) {
    newTitle = field.stringValue
    needsLayout = true
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      mainAction()
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      exitAction()
      return true
    default:
      return false
    }
  }

  private func mainAction() {
    if showDelete {
      workspace.liveState.editingAttribute = nil
      // Its pages with unsaved changes ask first ("Leave site?").
      app.actions.askBeforeLeaving(workspace.tabs, .close) { [app, workspace] in app.actions.deleteWorkspace(workspace) }
      return
    }
    var icon: String?
    if showSurpriseMe {
      let pick = RandomWorkspaceNames.all.randomElement() ?? ("…", "circle.fill")
      newTitle = pick.title
      setField(newTitle)
      icon = pick.icon
    } else if showCancel {
      newTitle = workspace.title ?? ""
      setField(newTitle)
      needsLayout = true
      return
    }
    app.actions.editWorkspace(workspace, title: newTitle, icon: icon ?? workspace.icon ?? "")
    workspace.liveState.editingAttribute = nil
  }

  /// Esc: an unnamed workspace is canceled only while nothing is in it but a fresh New Page (`BrowserActions.cancelNaming`):
  /// one holding pages (a new window's, named later) kept them.
  private func exitAction() {
    newTitle = workspace.title ?? ""
    app.actions.cancelNaming(workspace)
  }

  /// A click outside the settings cancels the workspace: they're still open since it was created to be named, and nothing
  /// was put in it (never named, no name typed, icon, Incognito and profile as created, nothing in it but a fresh New
  /// Page). An unnamed workspace's settings opened later never do. Beyond Esc's rule (`exitAction`): a click can land
  /// anywhere, so it never deletes a workspace in use. (`WorkspaceSettingsPopover.cancelsOnClickOutside`.)
  static func cancelsOnClickOutside(_ workspace: Workspace) -> Bool {
    let live = workspace.liveState
    guard live.editingAttribute != nil, let created = live.untouchedSinceCreated else { return false }
    return created == .init(workspace) && workspace.title?.isEmpty != false
      && live.typedTitle.trimmingCharacters(in: .whitespaces).isEmpty && workspace.onlyContainsFreshNewPage
  }

  /// The popover closed for a click outside it: a new workspace nothing was put in (`cancelsOnClickOutside`) is canceled
  /// as Esc cancels it, deleted, and the previous workspace comes back; the click does nothing else
  /// (`NewWorkspaceClickCancel`). Anything else just closes; a typed name is kept by `popoverClosed`. Called for a press
  /// in its browser window before AppKit's close (`NewWorkspaceClickCancel`), else by that close
  /// (`WorkspaceSettingsPresenter.popoverWillClose`). True: canceled. (`WorkspaceSettingsPopover.closedByClickOutside`.)
  @discardableResult
  static func closedByClickOutside(_ workspace: Workspace, app: AppState) -> Bool {
    let cancels = cancelsOnClickOutside(workspace)
    // A typed name is kept, here first (`popoverClosed` keeps it too): settings closed by their attribute can go without
    // that. Kept, it's the new workspace's first name, and Lazy Search opens in it (`onNamedAfterCreating`).
    let typed = workspace.liveState.typedTitle.trimmingCharacters(in: .whitespaces)
    if !cancels, !typed.isEmpty, typed != workspace.title {
      app.actions.editWorkspace(workspace, title: typed, icon: workspace.icon ?? "")
    }
    workspace.liveState.editingAttribute = nil
    guard cancels else { return false }
    app.actions.deleteWorkspace(workspace, undoable: false)
    return true
  }

  /// Closing the popover keeps a typed name (Esc reverts it first).
  /// A workspace the close canceled (Esc or a click outside, never named) is gone by now, and its settings go with it:
  /// the name field's tag goes as the close starts, not when the popover's fade ends (each showing builds a new view,
  /// so nothing reuses this one). Any other close keeps it through the fade, the content staying in its popover until
  /// it's out, with the keyboard: the settings counted as gone while their window still had the keyboard, and a click
  /// on the title right after Esc only took the keyboard back to the browser window, so they didn't open again.
  /// `replaced`: the title taking over shows them again at once (`anchorWillLeave`), in a new view, so these go now
  /// too.
  func popoverClosed(replaced: Bool = false) {
    if replaced || app.library.workspace(withID: workspace.id) == nil { ViewAnchors.untag(field) }
    // Handed to the colors' picker while being named: the name isn't given yet; the settings come back with it.
    guard workspace.liveState.namingHandoff == nil else { return }
    let title = newTitle.trimmingCharacters(in: .whitespaces)
    if !title.isEmpty, title != workspace.title { app.actions.editWorkspace(workspace, title: title, icon: workspace.icon ?? "") }
  }

  /// Whether the icon button's fill was the picker's at the last layout (nil before the first: the popover opens with it
  /// as it is).
  private var iconFillForPicker: Bool?

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let h = RowSize.workspaceTitle
    var y: CGFloat = 15
    // The icon button and the name. The button's color (`.primary` at 8 % while the picker shows) is under the popover's
    // `.animationWrapper(.easeInOut(duration: 0.15), value: showsIconPicker)`: its fill eases with the swap.
    let fillForPicker = editing == .icon
    let fillMotion = iconFillForPicker != nil && iconFillForPicker != fillForPicker ? AnimationPolicy.app(.easeInOut(duration: 0.15)) : nil
    iconFillForPicker = fillForPicker
    iconButton.setColor(NSColor.labelColor.opacity(fillForPicker ? 0.08 : 0), animation: fillMotion)
    iconButton.frame = CGRect(x: 15, y: y, width: h, height: h)
    if let icon = shown.icon {
      let key = IconKey(icon: icon, loaded: shown.loaded, appearance: appearance.name, scale: scale)
      if drawnIcon?.key != key,
         let drawn = WorkspaceIconImage.draw(icon, loaded: shown.loaded, color: nil, fontSize: 20, weight: .regular, box: h - 10, imageCornerRadius: 5,
                                            maxGlyphWidth: h - 2, appearance: appearance, scale: scale) {
        drawnIcon = (key, drawn)
        drawn.apply(to: iconLayer)
        iconLayer.contentsScale = scale
      }
      if let drawn = drawnIcon?.drawn { iconLayer.frame = drawn.frame.offsetBy(dx: 5, dy: 5) }
    }
    let box = CGRect(x: iconButton.frame.maxX + 8, y: y, width: Self.width - 15 - iconButton.frame.maxX - 8, height: h)
    nameBox.frame = box
    nameBox.backgroundColor = shown.background.highlighted(.low).cgColor(in: appearance)
    action.isHidden = !showsAction
    var end = box.maxX - 5
    if showsAction {
      action.show(surprise: showSurpriseMe, delete: showDelete, cancel: showCancel, accent: shown.accent, appearance: appearance)
      let s = action.fittingSize
      end -= s.width
      action.frame = CGRect(x: end, y: box.midY - s.height / 2, width: s.width, height: s.height)
      end -= 5
    }
    let fh = field.intrinsicContentSize.height
    field.frame = CGRect(x: box.minX + 10 - 2, y: box.midY - fh / 2, width: max(0, end - box.minX - 10 + 2), height: fh)
    y += h + 12
    // The settings (hidden under the icon picker).
    let showsPicker = editing == .icon
    // `.opacity(showsIconPicker ? 0 : 1)` outside the section's `.transaction { $0.animation = nil }`: the settings fade on
    // the swap's ease while the picker fades over them (the height snaps: `fittingSize` changes at once).
    let fadeMotion = laidOutPicker != nil && laidOutPicker != showsPicker ? swapMotion : nil
    laidOutPicker = showsPicker
    for view in ([preferences, profileHelp, incognitoHelp, incognitoBox, themeHelp, themeValue] as [NSView]) + [extensionsSection].compactMap({ $0 }) {
      Self.fade(view, to: showsPicker ? 0 : 1, motion: fadeMotion)
    }
    // The profile's button: under the picker 0, else its own (50 % while Incognito is on, `isEnabledButton`). Theme's too.
    Self.fade(profileButton, to: showsPicker ? 0 : (profileButton.isEnabledButton ? 1 : 0.5), motion: fadeMotion)
    Self.fade(themeStrip, to: showsPicker ? 0 : (shown.isPrivate ? 0.5 : 1), motion: fadeMotion)
    // The editor is as wide as its scroll view (280 pt and a legacy scroll bar), centered over the 280 pt section.
    let scroller = IconPicker.legacyScrollerWidth
    picker?.frame = CGRect(x: 15 - 12 - scroller / 2, y: y - 12, width: Self.width - 30 + 24 + scroller, height: max(settingsHeight, 220) + 12)
    let ps = preferences.intrinsicContentSize
    preferences.frame = CGRect(x: 15 - 2, y: y, width: ps.width, height: ps.height)
    y += preferencesHeight + 12
    func row(_ label: NSTextField, _ help: HelpIcon, dimmed: Bool, _ trailing: NSView, _ size: CGSize, height: CGFloat) {
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: 15 - 2, y: y + (height - ls.height) / 2, width: ls.width, height: ls.height)
      Self.fade(label, to: showsPicker ? 0 : (dimmed ? 0.5 : 1), motion: fadeMotion)
      // 8 pt after the label's words at their own width (the label's frame is that rounded up), the origin on a pixel
      // (measured 19 Nov: the "?" sat 0.74 px right and half a pixel high).
      let words = label.attributedStringValue.length > 0 ? label.attributedStringValue.size().width
        : (label.stringValue as NSString).size(withAttributes: [.font: label.font as Any]).width
      help.frame = Pixel.origin(CGRect(x: 15 + words + 8, y: y + (height - 16) / 2, width: 16, height: 16), scale: window?.backingScaleFactor ?? 2)
      trailing.frame = CGRect(x: Self.width - 15 - size.width, y: y + (height - size.height) / 2, width: size.width, height: size.height)
      y += height + 12
    }
    profileLabel.textColor = .labelColor
    row(profileLabel, profileHelp, dimmed: shown.isPrivate, profileButton, profileButton.fittingSize, height: profileRowHeight)
    incognitoLabel.textColor = (shown.isPrivate ? NSColor.labelColor : .secondaryLabelColor).opacity(shown.playground ? 0.5 : 1)
    let ss = incognito.intrinsicContentSize
    row(incognitoLabel, incognitoHelp, dimmed: false, incognitoBox, ss, height: incognitoRowHeight)
    incognito.frame = CGRect(origin: .zero, size: ss)
    if showsThemeRow {
      themeLabel.textColor = .labelColor
      let vs = themeValue.intrinsicContentSize
      row(themeLabel, themeHelp, dimmed: shown.isPrivate, themeValue, CGSize(width: min(ceil(vs.width), 150), height: ceil(vs.height)),
          height: themeLineHeight)
      // `row` went on 12 below the line: the strip sits 8 below it.
      // 5 pt taller for the chosen tile's badge, which hangs into the gap below, as the Extensions tiles' do.
      themeStrip.frame = CGRect(x: 15, y: y - 12 + 8, width: Self.width - 30, height: ThemeStrip.height + 5)
      y += 8 + ThemeStrip.height
    }
    // 80 % about the trailing edge's middle. The sublayer transform turns about the layer's anchor point `a`: a point p
    // draws at a + 0.8 (p − a) + t, and it should draw at (0.2 w, 0.1 h) + 0.8 p, so t = (0.2 w, 0.1 h) − 0.2 a.
    if let box = incognitoBox.layer {
      let a = CGPoint(x: box.anchorPoint.x * ss.width, y: box.anchorPoint.y * ss.height)
      box.sublayerTransform = CATransform3DConcat(CATransform3DMakeScale(0.8, 0.8, 1),
                                                  CATransform3DMakeTranslation(0.2 * ss.width - 0.2 * a.x, 0.1 * ss.height - 0.2 * a.y, 0))
    }
    incognito.contentFilters = []
    if let extensionsSection {
      let h = extensionsSection.height(width: Self.width - 30)
      extensionsSection.frame = CGRect(x: 15, y: y, width: Self.width - 30, height: h)
    }
  }

  /// The Theme row's tiles, in the Extensions tiles' size and grid (`PinnedExtensionsSection`: 48 × 32, r8, five columns
  /// in the width less the badges' 5 pt), so the two rows line up: App (the app's theme, "App" on the plate), Blush, Sage
  /// and Sky, and ••• for the full picker, which wears the workspace's colors when they're none of the three. The chosen
  /// one carries the Extensions tiles' pinned badge with a check, at the same corner (design rule G6: no ring). The
  /// color tiles and More colors open the same live picker. A color keeps the workspace's strength and grain,
  /// or the app's Personal ones when it has none (`WorkspaceTheme.seed`).
  // Design exception K6: colors are picked by sight, one click opening each in the picker with the window behind as
  // the preview; a menu hides them and closes on each pick (2026-12-10).
  final class ThemeStrip: NSView {
    static let height: CGFloat = PinnedExtensionsSection.tile.height
    /// The row's three colors, about a third of the hue circle apart and calm; the picker has the rest.
    static let quickColors = [CustomTheme.colorPresets[0], CustomTheme.colorPresets[3], CustomTheme.colorPresets[5]]
    /// •••'s dots: three of the picker's others, as far apart as the row's three.
    static let moreColors = [CustomTheme.colorPresets[1], CustomTheme.colorPresets[4], CustomTheme.colorPresets[6]]
    private let app: AppState
    private let workspace: Workspace
    /// App and the three colors: one choice, read as a radio group; ••• is a button beside it.
    private let choices = Choices()
    private let appTile: ThemeTile
    private let colorTiles: [ThemeTile]
    private let moreTile: ThemeTile
    private let badge: ChosenBadge
    /// The tile that carries the badge (`tiles`).
    private var chosen = 0
    private var tiles: [ThemeTile] { [appTile] + colorTiles + [moreTile] }

    private final class Choices: NSView {
      override var isFlipped: Bool { true }
    }

    /// The check on the chosen tile: the pin badge's pinned look (`ExtensionSettingsTile.PinBadge.paint`), 15 pt, 5 pt
    /// past the tile's bottom right corner, edged in the popover's color so it parts from a color under it. Only drawn:
    /// the tiles say which is chosen to VoiceOver.
    private final class ChosenBadge: NSView {
      private let app: AppState
      private let circle = StillShapeLayer()
      private let glyph = StillLayer()
      private var colors = PaletteColors()
      private var observation: StateObservation?

      init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        wantsLayer = true
        for layer in [circle, glyph] as [CALayer] {
          layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull()]
          self.layer?.addSublayer(layer)
        }
        observation = StateObservation(value: { [weak self] in self.map { PaletteColors($0.app.palette) } }, changed: { [weak self] _ in
          guard let self else { return }
          self.colors = PaletteColors(self.app.palette)
          self.needsLayout = true
        })
        colors = PaletteColors(app.palette)
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      override var isFlipped: Bool { true }
      override func isAccessibilityElement() -> Bool { false }
      override func hitTest(_ point: NSPoint) -> NSView? { nil }

      override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
      }

      override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ExtensionSettingsTile.PinBadge.paint(circle, glyph, symbol: "checkmark", on: true, accent: colors.accent,
                                             background: colors.background, ink: .staticBackground, cutout: 1.5, appearance: effectiveAppearance,
                                             scale: window?.backingScaleFactor ?? 2)
        CATransaction.commit()
      }
    }

    init(app: AppState, workspace: Workspace) {
      self.app = app
      self.workspace = workspace
      appTile = ThemeTile(app: app, kind: .app)
      colorTiles = Self.quickColors.map { ThemeTile(app: app, kind: .color($0)) }
      moreTile = ThemeTile(app: app, kind: .more)
      badge = ChosenBadge(app: app)
      super.init(frame: .zero)
      choices.setAccessibilityElement(true)
      choices.setAccessibilityRole(.radioGroup)
      choices.setAccessibilityLabel("Theme")
      addSubview(choices)
      for tile in [appTile] + colorTiles { choices.addSubview(tile) }
      addSubview(moreTile)
      addSubview(badge)
      appTile.setAccessibilityIdentifier("workspaceSettings.theme.app")
      appTile.action = { [weak self] in
        guard let self else { return }
        self.app.setWorkspaceTheme(nil, for: self.workspace.id)
      }
      for (tile, preset) in zip(colorTiles, Self.quickColors) {
        tile.setAccessibilityIdentifier("workspaceSettings.theme.\(preset.name)")
        ViewAnchors.tag(tile, "workspaceSettings.theme.\(preset.name)")
        tile.action = { [weak self] in
          guard let self else { return }
          self.app.openWorkspaceThemePicker(fromSettingsOf: self.workspace, preset: preset)
        }
      }
      moreTile.setAccessibilityIdentifier("workspaceSettings.theme.picker")
      moreTile.action = { [weak self] in
        guard let self else { return }
        self.app.openWorkspaceThemePicker(fromSettingsOf: self.workspace)
      }
      ViewAnchors.tag(moreTile, "workspaceSettings.theme.picker")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Only the tiles take clicks: the badge's 5 pt below them is the popover's.
    override func hitTest(_ point: NSPoint) -> NSView? {
      let hit = super.hitTest(point)
      return hit === self || hit === choices ? nil : hit
    }

    /// The workspace's colors (nil: the app's theme, `appTheme`) and whether they can change here (not while it's
    /// incognito).
    func show(_ theme: CustomTheme?, appTheme: ColorSchemeSetting, enabled: Bool) {
      let quick = Self.quickColors.firstIndex { theme?.uses($0) == true }
      appTile.show(selected: theme == nil, tip: "App theme, \(appTheme.title)")
      for (k, tile) in colorTiles.enumerated() {
        let preset = Self.quickColors[k]
        tile.show(selected: quick == k, fills: [CustomTheme.swatch(preset.theme.main)], tip: preset.name)
      }
      // Colors none of the three are: ••• wears them, its dots kept, so the way to the picker never changes.
      let own = quick == nil ? theme : nil
      moreTile.show(selected: own != nil, fills: own?.dots.map(CustomTheme.swatch) ?? [], tip: "More colors",
                    spoken: own.map { "More colors, now \($0.colorNames)" } ?? "More colors")
      chosen = theme == nil ? 0 : quick.map { $0 + 1 } ?? tiles.count - 1
      for tile in tiles { tile.isEnabled = enabled }
      needsLayout = true
    }

    override func layout() {
      super.layout()
      // `PinnedExtensionsSection.layout()`'s grid: five columns at equal widths in the width less the badges' 5 pt, each
      // tile at its column's leading edge.
      let size = PinnedExtensionsSection.tile
      let pitch = (bounds.width - 5 - 4 * 8) / 5 + 8
      choices.frame = bounds
      for (k, tile) in tiles.enumerated() {
        tile.frame = CGRect(x: (CGFloat(k) * pitch).rounded(), y: 0, width: size.width, height: size.height)
      }
      // `ExtensionSettingsTile`'s pin badge spot.
      let tile = tiles[chosen].frame
      badge.frame = CGRect(x: tile.maxX - 15 + 5, y: tile.maxY - 15 + 5, width: 15, height: 15)
    }
  }

  /// One of the Theme row's tiles (`ThemeStrip`): `StandardButton`'s hover and 0.97 press on an r8 continuous plate (the
  /// Extensions tile's: primary 6 %, 10 % hovered), or on its colors (hard-edged bands, never a blend: design rule C1)
  /// under a light veil while hovered, with no edge: a gray one made the colors murky.
  /// App has "App" (11 pt medium) in the middle; ••• three 5 pt dots 3 pt apart, in three of the picker's hues at full
  /// color, or in the colors' readable ink. Which one is chosen, the strip's badge shows. The Extensions
  /// tile's keyboard stop: with Full Keyboard Access, while drawn, an r8 focus ring, Space or Return.
  // Design exception C10: the color tiles and the dots are full color with no edge, under 3:1 on a tinted popover;
  // darkened to 3:1 or edged in gray they looked murky. Their tooltips and VoiceOver name each one (2026-12-12).
  final class ThemeTile: StandardButton {
    enum Kind {
      case app
      case color(CustomTheme.Preset)
      case more
    }

    private let app: AppState
    let kind: Kind
    private let label = Label(labelWithString: "App")
    private let dots = (0..<3).map { _ in StillLayer() }
    private let veil = StillLayer()
    private var bands: [StillLayer] = []
    private var fills: [RGBA] = []
    private var tipText = ""
    private var tip: ToolTip?

    init(app: AppState, kind: Kind) {
      self.app = app
      self.kind = kind
      super.init(frame: .zero)
      radius = 8
      for sublayer in [veil] + dots {
        sublayer.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
      }
      veil.opacity = 0
      content.layer?.addSublayer(veil)
      switch kind {
      case .app:
        DewType.track(label, 11, weight: .medium)
        label.textColor = .labelColor
        content.addSubview(label)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel("App theme")
      case .color(let preset):
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(preset.name)
      case .more:
        for dot in dots {
          dot.cornerRadius = 2.5
          content.layer?.addSublayer(dot)
        }
        setAccessibilityRole(.button)
      }
      tip = ToolTip(on: self, app: app) { [weak self] in self.map { [DewToolTip($0.tipText)] } ?? [] }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Whether it's the workspace's choice, its colors (none: the plate), its tooltip and what VoiceOver says for •••.
    func show(selected: Bool, fills: [RGBA] = [], tip: String, spoken: String? = nil) {
      self.fills = fills
      tipText = tip
      switch kind {
      case .more: setAccessibilityLabel(spoken ?? tip)
      case .app:
        // It names the app's theme as it is now ("App theme, Magic"), as its tooltip does.
        setAccessibilityLabel(tip)
        setAccessibilityValue(NSNumber(value: selected))
      case .color: setAccessibilityValue(NSNumber(value: selected))
      }
      if fills.isEmpty {
        color = NSColor.labelColor.opacity(0.06)
        hoveredColor = NSColor.labelColor.opacity(0.1)
        pressedColor = nil
      } else {
        color = .clear
        hoveredColor = .clear
        pressedColor = .clear
      }
      needsLayout = true
    }

    override func hoverChanged() {
      LayerMotion.replace(veil, "opacity", to: NSNumber(value: hovering && !fills.isEmpty ? 1 : 0),
                          animation: AnimationPolicy.app(.easeInOut(duration: 0.1)))
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let size = bounds.size
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      while bands.count < fills.count {
        let band = StillLayer()
        band.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        content.layer?.insertSublayer(band, below: veil)
        bands.append(band)
      }
      for (k, band) in bands.enumerated() {
        band.isHidden = k >= fills.count
        guard k < fills.count else { continue }
        let x0 = (size.width * CGFloat(k) / CGFloat(fills.count)).rounded(), x1 = (size.width * CGFloat(k + 1) / CGFloat(fills.count)).rounded()
        band.frame = CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)
        band.backgroundColor = NSColor.theme(fills[k]).cgColor(in: appearance)
      }
      veil.frame = CGRect(origin: .zero, size: size)
      // Hovered, a step lighter, as `StandardButton`'s own color goes.
      veil.backgroundColor = NSColor.white.withAlphaComponent(0.2).cgColor
      switch kind {
      case .app:
        let ls = label.intrinsicContentSize
        label.frame = CGRect(x: ((size.width - ceil(ls.width)) / 2).rounded(), y: ((size.height - ls.height) / 2).rounded(),
                             width: ceil(ls.width), height: ls.height)
      case .color:
        break
      case .more:
        // On its colors: whichever of near-black and white reads best over every band. On the plate: three of the
        // picker's hues at full color (HSLuv saturation 100), never darkened toward the plate's contrast, which turned
        // them brown and gray on a tinted popover.
        let inks = [RGBA(r: 0.1, g: 0.1, b: 0.1), RGBA(r: 1, g: 1, b: 1)]
        let ink = inks.max { $0.minimumContrast(over: fills) < $1.minimumContrast(over: fills) } ?? inks[0]
        let x0 = ((size.width - (3 * 5 + 2 * 3)) / 2).rounded(), y = ((size.height - 5) / 2).rounded()
        for (k, dot) in dots.enumerated() {
          let hue = ThemeStrip.moreColors[k].theme.main.hue
          let color = RGBA(hsluv: HSLuvColor(hue: hue, saturation: 100, lightness: appearance.isDark ? 70 : 58))
          let shown = fills.isEmpty ? color : ink
          dot.backgroundColor = NSColor.theme(shown).cgColor(in: appearance)
          dot.frame = CGRect(x: x0 + CGFloat(k) * 8, y: y, width: 5, height: 5)
        }
      }
      CATransaction.commit()
    }

    // With Full Keyboard Access a Tab stop, as an Extensions tile is: not while it's faded under the icon picker, an r8
    // ring round it, Space or Return press it.
    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && isEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && AccessibilityFixes.isDrawn(self) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
    override func keyDown(with event: NSEvent) {
      guard isEnabled, ExtensionSettingsTile.isPress(event) else { return super.keyDown(with: event) }
      action?()
    }
  }

  /// "?" (secondary at 50 %) whose tooltip says what the row does.
  final class HelpIcon: NSView {
    private let glyph = StillLayer()
    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.addSublayer(glyph)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
      super.layout()
      if let image = SymbolImages.image("questionmark.circle.fill", pointSize: 13, color: NSColor.secondaryLabelColor.opacity(0.5),
                                       appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = Pixel.centered(image.size, on: CGPoint(x: bounds.midX, y: bounds.midY), scale: window?.backingScaleFactor ?? 2)
      }
    }
  }

  /// The profile's menu button (`ProfilePickerMenu`): its badge (16 pt: the initial on its color), its name and ⇕ (9 pt
  /// semibold, secondary), 7 × 3 pt in.
  final class ProfileButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    // Its 50 % comes from the settings' layout (a fade with the rest as the icon picker closes).
    var isEnabledButton = true { didSet { if isEnabledButton != oldValue { Pointer.refresh(self); superview?.needsLayout = true } } }
    private let badge = StillLayer()
    private let initial = Label(labelWithString: "")
    private let name = Label(labelWithString: "")
    private let chevron = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      badge.cornerRadius = 8
      layer?.addSublayer(badge)
      initial.font = NSFont(descriptor: DewType.font(16 * 0.55, weight: .semibold).fontDescriptor.withDesign(.rounded)!, size: 16 * 0.55)
      initial.alignment = .center
      addSubview(initial)
      DewType.track(name, 13)
      addSubview(name)
      layer?.addSublayer(chevron)
      setAccessibilityRole(.popUpButton)
      setAccessibilityElement(true)
      Pointer.button(self) { [weak self] in self?.isEnabledButton ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The button's row: the 16 pt badge, the name and the ⇕, 5 pt apart, 7 pt in each side; the name as wide as its
    /// words, the symbol as wide as its image (9 pt for the 9 pt semibold ⇕). With the label's frame − 4 and 8 for the
    /// ⇕ it was 5 pt narrower, so the trailing button sat 2 px right of the reference (20 Nov;
    /// measured: 102 pt for "Personal").
    ///
    /// Rounded up to a device pixel, not a whole point: at 2x "Personal" is half a point narrower than a whole point,
    /// which put the badge and name 1-1.5 px left of the reference (macOS 27 at 2x: badge center 437.4 px vs 438.9).
    /// At 1x a pixel is a point.
    private var wordsWidth: CGFloat {
      let scale = window?.backingScaleFactor ?? 2
      return ceil(name.attributedStringValue.size().width * scale) / scale
    }
    private var chevronWidth: CGFloat { chevron.bounds.width > 0 ? chevron.bounds.width : 9 }

    override var fittingSize: NSSize {
      NSSize(width: 7 + 16 + 5 + wordsWidth + 5 + chevronWidth + 7, height: 16 + 6)
    }

    func show(_ profile: BrowserProfile, appearance: NSAppearance, scale: CGFloat) {
      let color = Self.color(profile.color)
      badge.backgroundColor = color.cgColor(in: appearance)
      initial.stringValue = profile.initial
      letterColor = NSColor.white.readable(on: color)
      name.stringValue = profile.name
      name.textColor = NSColor.labelColor.opacity(hovering ? 0.9 : 0.7)
      fadePieces()
      setAccessibilityLabel(profile.name)
      if let image = SymbolImages.image("chevron.up.chevron.down", pointSize: 9, weight: .semibold, color: .secondaryLabelColor, appearance: appearance,
                                       scale: scale) {
        image.apply(to: chevron)
        chevron.bounds = CGRect(origin: .zero, size: image.size)
        chevronSymbol = image
      }
      needsLayout = true
    }

    /// `ProfileColor.color`: the tag color of the same name.
    static func color(_ color: ProfileColor) -> NSColor {
      switch color {
      case .red: return .brandRed
      case .orange: return .brandOrange
      case .yellow: return Swatch.yellow
      case .green: return Swatch.green
      case .teal: return Swatch.teal
      case .blue: return Swatch.blue
      case .purple: return .brandPurple
      case .pink: return Swatch.pink
      }
    }

    override func layout() {
      super.layout()
      badge.frame = CGRect(x: 7, y: (bounds.height - 16) / 2, width: 16, height: 16)
      let iss = initial.intrinsicContentSize
      initial.frame = CGRect(x: badge.frame.midX - iss.width / 2, y: badge.frame.midY - iss.height / 2, width: iss.width, height: iss.height)
      let ns = name.intrinsicContentSize
      name.place(text: CGRect(x: badge.frame.maxX + 5, y: (bounds.height - ns.height) / 2, width: wordsWidth, height: ns.height))
      let slot = CGRect(x: badge.frame.maxX + 5 + wordsWidth + 5, y: 0, width: chevronWidth, height: bounds.height)
      if let chevronSymbol {
        // Centered, on a pixel (`Rendered.origin`).
        chevron.frame = CGRect(origin: chevronSymbol.origin(centeredIn: slot, scale: window?.backingScaleFactor ?? 2), size: chevronSymbol.size)
      } else {
        chevron.position = CGPoint(x: slot.midX, y: slot.midY)
      }
    }
    private var chevronSymbol: SymbolImages.Rendered?

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true; name.textColor = NSColor.labelColor.opacity(0.9); fadePieces() }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; name.textColor = NSColor.labelColor.opacity(0.7); fadePieces() }

    /// `.buttonStyle(.basic)`: the label at 70 % (90 % hovered), each piece faded on its own: the badge, its letter
    /// over it and the ⇕ each at that opacity, the name in its color. With only the name faded, the ⇕ read 148 for the
    /// reference's 109 in dark; 0.7 of it is 110.
    private func fadePieces() {
      let a: Float = hovering ? 0.9 : 0.7
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      badge.opacity = a
      chevron.opacity = a
      CATransaction.commit()
      // The letter's opacity in its color (a fade by alphaValue rounds a level apart).
      initial.textColor = letterColor.opacity(Double(a))
    }
    private var letterColor: NSColor = .white
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { if isEnabledButton { action?() } }
  }
}

/// Shows the settings popover beside the title while its workspace is being edited, the sidebar on screen
/// (`WorkspaceTitleView`'s `.popover`): closed by a click outside (the attribute cleared), or by the attribute.
@MainActor
final class WorkspaceSettingsPresenter: NSObject, NSPopoverDelegate {
  private let app: AppState
  private var popover: DewPopover?
  private var settings: WorkspaceSettings?
  /// The popover's fill following the palette (`popoverFill`), while it's open.
  private var fillObservation: StateObservation?
  /// Closed by a click outside it while still editing (the binding's `set(false)`): the title keeps when, so that click,
  /// on the title itself, doesn't open it again (`closedAt`). Told before the close cancels a new workspace.
  var onClosedByClick: (() -> Void)?

  init(app: AppState) {
    self.app = app
  }

  func update(anchor: NSView, workspace: Workspace?, sidebarShown: Bool) {
    let shows = workspace.map { $0.liveState.editingAttribute != nil } == true && sidebarShown && anchor.window != nil
    if shows, let workspace {
      if let settings, settings.workspace === workspace, let popover, popover.isShown {
        popover.contentSize = settings.fittingSize
        return
      }
      // The sidebar shown again (`sidebarShown`) is placed after this, from past the window's left edge: the popover
      // opens once the title is in the window's bounds. NSPopover shows nothing beside a view out there, and the
      // settings never opened.
      guard Self.inWindow(anchor) else {
        openWhenPlaced(anchor: anchor, workspace: workspace)
        return
      }
      close()
      let view = WorkspaceSettings(app: app, workspace: workspace)
      let controller = NSViewController()
      controller.view = view
      view.frame = CGRect(origin: .zero, size: view.fittingSize)
      let popover = DewPopover()
      // the whole title: its extensions' clicks go through.
      popover.anchorClickOnlyCloses = false
      popover.contentViewController = controller
      popover.contentSize = view.fittingSize
      popover.behavior = .transient
      popover.animates = app.preferences.enableAnimations
      popover.delegate = self
      popover.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
      self.popover = popover
      settings = view
      // The settings' own change (the icon picker opening or closing) sizes the popover, whichever observation runs first.
      view.fittingSizeChanged = { [weak self, weak view] in
        guard let self, let view, self.settings === view, let popover = self.popover, popover.isShown else { return }
        let size = view.fittingSize
        if popover.contentSize != size { popover.contentSize = size }
      }
      // Beside the title, on the page's side: leading with the sidebar on the right.
      popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: app.layout.sidebarOnRight ? .minX : .maxX)
      app.layout.showingLeftPanelPopover = true
      // `popoverFill`: the theme's background at the frame's glass fill, over the popover's arrow too. Kept up with the
      // palette: read once as it opened, it kept the colors from before the new page's picture had given the palette
      // its own (the fill 1 level off in light, 2 in dark, in every capture of it).
      fillObservation?.cancel()
      fillObservation = nil
      if controller.view.superview != nil {
        let paint = { [weak self, weak content = controller.view] in
          guard let self, let content else { return }
          DewPopoverFill.paint(.frost, DewPopoverFill.Colors(self.app.palette), under: content)
        }
        paint()
        fillObservation = StateObservation(read: { [weak self] in
          guard let self else { return }
          _ = self.app.palette.background
          _ = self.app.palette.frameGlassFillOpacity(dark: true)
          _ = self.app.palette.frameGlassFillOpacity(dark: false)
        }, changed: { _ in paint() })
      }
    } else {
      close()
    }
  }

  /// The anchor's frame in its window reaches into the window's content (not parked past its left edge).
  private static func inWindow(_ anchor: NSView) -> Bool {
    guard let content = anchor.window?.contentView, !anchor.isHiddenOrHasHiddenAncestor else { return false }
    let rect = anchor.convert(anchor.bounds, to: nil)
    return rect.maxX > 0 && rect.intersects(content.convert(content.bounds, to: nil))
  }

  /// A retry pending for a title not yet placed (`update`), and how many turns it has left.
  private var placeRetry: Int?

  /// Asks again on the next turns, while the title is still being placed (about a second at most: a slide in is 0.3 s).
  private func openWhenPlaced(anchor: NSView, workspace: Workspace) {
    guard placeRetry == nil else { return }
    placeRetry = 20
    func retry() {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak anchor, weak workspace] in
        MainActor.assumeIsolated {
          guard let self, let left = self.placeRetry else { return }
          guard let anchor, let workspace, left > 0 else { self.placeRetry = nil; return }
          if Self.inWindow(anchor) {
            self.placeRetry = nil
            self.update(anchor: anchor, workspace: workspace, sidebarShown: self.app.layout.sidebarVisible)
          } else {
            self.placeRetry = left - 1
            retry()
          }
        }
      }
    }
    retry()
  }

  /// The title it's shown beside is about to leave the window (the sidebar swapping the column's title for the
  /// workspace row's, or back): closed here, before AppKit would close it for the title's move and that close count as
  /// a click outside, which cancels a new workspace still being named. The attribute stays, so the title taking over
  /// shows the settings again.
  func anchorWillLeave() { close(replaced: true) }

  private func close(replaced: Bool = false) {
    placeRetry = nil
    fillObservation?.cancel()
    fillObservation = nil
    guard let popover else { return }
    self.popover = nil
    settings?.popoverClosed(replaced: replaced)
    settings = nil
    popover.delegate = nil
    popover.performClose(nil)
    app.layout.showingLeftPanelPopover = false
  }

  /// AppKit closing it (a click outside, the transient close): told as it starts, not once its fade ends: during the
  /// press, before the window gets it, so the release on the title or ⋯ sees `closedAt` (with the fade the release came
  /// first, and a new workspace's toggle cleared its attribute instead of canceling it).
  func popoverWillClose(_ notification: Notification) {
    guard popover != nil else { return }
    let closed = settings
    settings = nil
    popover = nil
    app.layout.showingLeftPanelPopover = false
    // Closed by a click outside: the attribute goes too, and a new workspace nothing was put in is canceled, before its
    // settings hear they closed (`popoverClosed`: a canceled workspace's go with it).
    if let workspace = closed?.workspace, workspace.liveState.editingAttribute != nil {
      onClosedByClick?()
      WorkspaceSettings.closedByClickOutside(workspace, app: app)
    }
    closed?.popoverClosed()
  }
}

/// What shared code (the E2E) calls on the workspace settings popover: its statics are the settings' own
/// (`WorkspaceSettings`).
enum WorkspaceSettingsPopover {
  @discardableResult
  @MainActor static func closedByClickOutside(_ workspace: Workspace, app: AppState) -> Bool {
    WorkspaceSettings.closedByClickOutside(workspace, app: app)
  }
}
