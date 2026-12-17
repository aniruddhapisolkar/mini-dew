import AppKit
import DewCore

/// The extensions' views for the shell's slots (the title pill's `pillCluster`; `ExtensionsSettingsSlot` and
/// `ExtensionsSideSlot`; RootView.swift's anchored popup layer; the top bar's side-panel title; the side panel and page
/// overlays). Each is nil where the slot shows nothing (no extensions system, no passwords).
@MainActor
enum ExtensionShellSlots {
  /// The right panel's `.extensions`, `.modal(.extensionPopup)` and `.modal(.extensionSidePanel(id))` views.
  static func sideView(app: AppState) -> NSView? {
    switch app.rightPanel.sideViewType {
    case .extensions: return ExtensionsSideSlot(app: app, showsPopup: false)
    case .modal(.extensionPopup): return ExtensionsSideSlot(app: app, showsPopup: true)
    case .modal(.extensionSidePanel(let id)):
      guard let extensions = app.extensions else { return nil }
      return ExtensionSidePanel(app: app, system: extensions, extensionID: id)
    default: return nil
    }
  }

  /// The side card's title while an extension's side panel shows (TopBarView.swift's `extensions.sidePanelTitle(id)`).
  static func sidePanelTitle(app: AppState) -> NSView? {
    guard let id = app.rightPanel.extensionSidePanelID, app.rightPanel.showing, let extensions = app.extensions else { return nil }
    return ExtensionSidePanelTitle(app: app, system: extensions, extensionID: id)
  }

  /// The workspace's pinned extensions in the main page's title pill (`ExtensionsSystem.pillCluster`); set its
  /// `workspaceID` to the one in front.
  static func pillCluster(app: AppState, workspaceID: UUID) -> ExtensionPillCluster? {
    guard let extensions = app.extensions else { return nil }
    return ExtensionPillCluster(app: app, system: extensions, workspaceID: workspaceID)
  }

  /// The workspace settings popover's "Extensions" section; its height at a width is `height(width:)`.
  static func settingsSection(app: AppState, workspace: Workspace) -> PinnedExtensionsSection? {
    guard let extensions = app.extensions else { return nil }
    return PinnedExtensionsSection(app: app, system: extensions, workspaceID: workspace.id)
  }

  /// The anchored popup's layer over the shell (above the pages and the floating sidebar, under modals); `place(size:topBarBottom:)`.
  static func anchoredPopupLayer(app: AppState) -> ExtensionAnchoredPopupLayer? {
    guard let extensions = app.extensions else { return nil }
    return ExtensionAnchoredPopupLayer(app: app, system: extensions)
  }

  /// Over a page view (set its frame to the page view's): the logins' list, then the addresses' and cards'
  /// (PaneCards.swift's `pageOverlays`). Takes clicks only on a list that shows.
  static func pageSuggestions(app: AppState, tab: BrowserTab) -> PageSuggestions? {
    guard app.passwords != nil else { return nil }
    return PageSuggestions(app: app, tabID: tab.id)
  }
}

/// The page's suggestion lists, each over the whole page view (`SuggestionsOverlay`).
@MainActor
final class PageSuggestions: NSView {
  private var overlays: [SuggestionsOverlay] = []

  init(app: AppState, tabID: UUID) {
    super.init(frame: .zero)
    if let passwords = app.passwords {
      overlays.append(SuggestionsOverlay(app: app, source: .passwords(passwords), tabID: tabID))
      if let autofill = passwords.autofill { overlays.append(SuggestionsOverlay(app: app, source: .autofill(autofill), tabID: tabID)) }
    }
    for overlay in overlays { addSubview(overlay) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    for overlay in overlays.reversed() {
      if let hit = overlay.hitTest(local) { return hit }
    }
    return nil
  }

  override func layout() {
    super.layout()
    for overlay in overlays { overlay.frame = bounds }
  }
}

/// `ExtensionsSideSlot`: the manager, or the docked popup while one is docked (`showsPopup`) or has just gone back to
/// its icon while the panel slides shut (`ExtensionsSystem.leavingSide`); without extensions, the puzzle piece (large
/// title, secondary) over "Extensions" (headline), centered.
@MainActor
final class ExtensionsSideSlot: NSView {
  private let app: AppState
  private let showsPopup: Bool
  private var shown: NSView?
  /// The Extensions list over the docked popup while it goes after its ‹ Back (`ExtensionsSystem.backClosing`).
  private var backList: NSView?
  private var shownPopup: Bool?
  private var observation: StateObservation?

  init(app: AppState, showsPopup: Bool) {
    self.app = app
    self.showsPopup = showsPopup
    super.init(frame: .zero)
    observation = StateObservation(read: { [weak self] in
      _ = self?.app.extensions?.sidePopupExtensionID
      _ = self?.app.extensions?.leavingSide?.extensionID
      _ = self?.app.extensions?.backClosing != nil
    }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func sync() {
    guard let extensions = app.extensions else {
      if shown == nil {
        let empty = EmptyState()
        addSubview(empty)
        shown = empty
      }
      return
    }
    // Going after its ‹ Back (`ExtensionsSystem.backClosing`): the popup stays as it was (the same view, its page in it) at
    // opacity 0, taking no clicks and out of VoiceOver's tree, under the Extensions list (the manager the Extensions slot
    // shows), until a frame with the list was shown and its page closes (`SidePopupBackCloser`).
    let closing = showsPopup && extensions.backClosing != nil
    let popup = showsPopup && (extensions.sidePopupExtensionID != nil || extensions.leavingSide != nil || closing)
    if popup != shownPopup {
      shownPopup = popup
      shown?.removeFromSuperview()
      let view: NSView = popup ? ExtensionSidePopup(app: app, system: extensions) : ExtensionsManager(app: app, system: extensions)
      addSubview(view, positioned: .below, relativeTo: backList)
      shown = view
      needsLayout = true
    }
    (shown as? ExtensionSidePopup)?.retiring = closing
    shown?.alphaValue = closing ? 0 : 1
    if closing, backList == nil {
      let list = ExtensionsManager(app: app, system: extensions)
      addSubview(list)
      list.frame = bounds
      list.layoutSubtreeIfNeeded()
      backList = list
      extensions.backListJoined()
    } else if !closing, let list = backList {
      list.removeFromSuperview()
      backList = nil
    }
  }

  override func layout() {
    super.layout()
    shown?.frame = bounds
    backList?.frame = bounds
  }

  final class EmptyState: NSView {
    private let glyph = StillLayer()
    private let label = wrappingLabel("Extensions", size: 13, weight: .bold, alignment: .center, lines: 1)

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.addSublayer(glyph)
      addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let g = SymbolImages.image("puzzlepiece.extension.fill", pointSize: 26, color: .secondaryLabelColor, appearance: effectiveAppearance,
                                scale: window?.backingScaleFactor ?? 2)
      let gh = g?.size.height ?? 0
      let l = label.intrinsicContentSize
      let top = (bounds.height - gh - 8 - l.height) / 2
      if let g {
        g.apply(to: glyph)
        glyph.frame = CGRect(x: (bounds.width - g.size.width) / 2, y: top, width: g.size.width, height: g.size.height)
      }
      label.frame = CGRect(x: 0, y: top + gh + 8, width: bounds.width, height: l.height)
    }
  }
}
