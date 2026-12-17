import AppKit
import DewCore

/// The previews a dragged workspace tile and a dragged favorite hang from the cursor with, for the drag panel
/// (`DragPreviewPanel.show`): each is the panel's whole size with its tile placed in it: the workspace tile at the top,
/// centered across; the favorite's, its panel's own size, filling it.
@MainActor
enum SidebarDragPreviews {
  struct Preview {
    let view: NSView
    let size: CGSize
    let cursorOffsetFromTop: CGFloat
  }

  /// A workspace tile: the column's tile, picked (38 pt), in a 190 × 175 panel, 18 pt under the cursor's top.
  static func workspace(_ workspace: Workspace, app: AppState) -> Preview {
    let size = CGSize(width: max(Metrics.workspaceTileSize + 20, 190), height: 175)
    return Preview(view: WorkspaceDragPreview(app: app, workspace: workspace, panel: size), size: size, cursorOffsetFromTop: 18)
  }

  /// A favorite: its tile as wide as it is in the grid, 20 pt down, the panel 40 pt larger each way for its shadow.
  static func favorite(_ tab: BrowserTab, app: AppState) -> Preview {
    let favorites = tab.favoriteScope.map { app.library.favorites(in: $0) } ?? []
    let place = favorites.firstIndex(of: tab) ?? 0
    let width = app.sidebar.dropFrames.favorites.map { section -> CGFloat in
      let places = FavoriteGrid.places(favorites: favorites.count, limit: app.library.favoriteLimit, width: section.width)
      return FavoriteGrid.frames(places: places, width: section.width).dropFirst(place).first?.width ?? 72
    } ?? 72
    let size = CGSize(width: width + 40, height: FavoriteGrid.tileHeight + 40)
    return Preview(view: FavoriteDragPreview(app: app, tab: tab, width: width, panel: size), size: size,
                   cursorOffsetFromTop: 20 + FavoriteGrid.tileHeight / 2)
  }
}

/// `WorkspaceTileView(isSelected: true)` at 38 pt: the selection's tile color (r10), the unread glow in the accent, the
/// icon (18 pt medium in a 24 pt box, images r5), the incognito corner badge at full ink.
@MainActor
final class WorkspaceDragPreview: NSView {
  private let app: AppState
  private let workspace: Workspace
  private let tile: CGRect
  private let fill = StillShapeLayer()
  private let icon = StillLayer()
  private let corner = StillLayer()
  private let cornerGlow = StillLayer()
  private let cornerHalo = StillLayer()
  private var observation: StateObservation?

  /// What the tile draws, read in its observation: `layout()` reads only this.
  private struct Shown: Equatable {
    var tile = NSColor.clear
    var accent = NSColor.clear
    var background = NSColor.clear
    var showBadge = false
    var icon: WorkspaceIcon?
    var loaded: NSImage?
    var isPrivate = false
    var incognitoIcon = false

    init() {}

    @MainActor init(_ app: AppState, _ workspace: Workspace) {
      let palette = app.palette
      tile = palette.neutralSelection?.tile ?? palette.accentComplement.opacity(0.25)
      accent = palette.accent
      background = palette.background
      showBadge = workspace.showBadge
      let shown: WorkspaceIcon = workspace.workspaceIcon
      icon = shown
      loaded = WorkspaceIconImage.loadedImage(shown)
      isPrivate = workspace.isPrivate
      incognitoIcon = Workspace.isIncognitoIcon(workspace.icon)
    }
  }

  private var shown = Shown()

  init(app: AppState, workspace: Workspace, panel: CGSize) {
    self.app = app
    self.workspace = workspace
    let side = Metrics.workspaceTileSize
    // At the panel's top, centered across: centered both ways it hung 68.5 pt too low under the pointer.
    tile = CGRect(x: (panel.width - side) / 2, y: 0, width: side, height: side)
    super.init(frame: CGRect(origin: .zero, size: panel))
    wantsLayer = true
    for l in [fill, icon, cornerHalo, cornerGlow, corner] as [CALayer] {
      l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull()]
      layer?.addSublayer(l)
    }
    shown = Shown(app, workspace)
    observation = StateObservation(value: { [weak self] in self.map { Shown($0.app, $0.workspace) } ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = Shown(self.app, self.workspace)
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let palette = self.shown
    fill.frame = bounds
    fill.path = Shapes.continuous(tile, radius: 10)
    fill.fillColor = palette.tile.cgColor(in: appearance)
    fill.shadowColor = palette.accent.cgColor(in: appearance)
    fill.shadowOpacity = palette.showBadge ? 0.5 : 0
    fill.shadowRadius = 4
    fill.shadowOffset = .zero
    let shown: WorkspaceIcon = palette.icon ?? .symbolOrEmoji("plus")
    if let drawn = WorkspaceIconImage.draw(shown, loaded: palette.loaded, color: nil, fontSize: 18, weight: .medium, box: 24,
                                          imageCornerRadius: 5, maxGlyphWidth: 38, appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: tile.midX - 12, dy: tile.midY - 12)
    }
    // The badge 2 pt in from the icon box's top-right corner (12 pt box), full ink (picked); no glow (only the quick
    // workspaces' bolt glowed, and it went with them).
    let image: SymbolImages.Rendered?
    let glows = false
    if palette.isPrivate {
      image = palette.incognitoIcon ? nil
        : SymbolImages.image(DewSymbol.incognito.rawValue, imageHeight: 9, color: .labelColor, appearance: appearance, scale: scale)
    } else {
      image = nil
    }
    for l in [corner, cornerGlow, cornerHalo] { l.isHidden = image == nil }
    guard let image else { return }
    let box = CGRect(x: tile.maxX - 2 - 12, y: tile.minY + 2, width: 12, height: 12)
    // Centered in the box on whole pixels.
    let origin = image.origin(centeredIn: box, scale: scale)
    for l in [corner, cornerGlow, cornerHalo] {
      l.contents = image.image
      l.contentsScale = scale
      l.bounds = CGRect(origin: .zero, size: image.size)
      l.position = CGPoint(x: origin.x + image.size.width / 2, y: origin.y + image.size.height / 2)
    }
    corner.shadowColor = palette.background.cgColor(in: appearance)
    corner.shadowOpacity = 1
    corner.shadowRadius = 1
    corner.shadowOffset = .zero
    for (l, radius, amount) in [(cornerGlow, CGFloat(2), Float(glows ? 0.8 : 0)), (cornerHalo, CGFloat(5), Float(glows ? 0.3 : 0))] {
      l.shadowColor = palette.accent.cgColor(in: appearance)
      l.shadowRadius = radius
      l.shadowOffset = .zero
      l.shadowOpacity = amount
    }
  }
}

/// `FavoriteDragPreviewView`: the favorite's favicon (18 pt, r3.8) on its tile's surface (a light chip, white at 42 % / 6 %
/// dark, the favorites' tint at 14 %, in the favorites' emboss), as wide as in the grid, 20 pt down.
@MainActor
final class FavoriteDragPreview: NSView {
  private let app: AppState
  private let tileFrame: CGRect
  private let chip = StillShapeLayer()
  private let tint = StillShapeLayer()
  private let emboss = Emboss()
  private let favicon: Favicon
  /// `favoriteTint`'s accent, kept from its observation: `layout()` reads only this.
  private var accent = NSColor.clear
  private var observation: StateObservation?

  init(app: AppState, tab: BrowserTab, width: CGFloat, panel: CGSize) {
    self.app = app
    // The content (the tile 20 pt down) centered in the panel.
    let content = CGSize(width: width, height: FavoriteGrid.tileHeight + 20)
    let origin = CGPoint(x: (panel.width - content.width) / 2, y: (panel.height - content.height) / 2)
    tileFrame = CGRect(x: origin.x, y: origin.y + 20, width: width, height: FavoriteGrid.tileHeight)
    favicon = Favicon(app: app)
    super.init(frame: CGRect(origin: .zero, size: panel))
    wantsLayer = true
    for l in [chip, tint] { l.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()] }
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(chip)
    layer?.addSublayer(tint)
    layer?.addSublayer(emboss.light)
    favicon.tab = tab
    favicon.size = 18
    favicon.cornerRadius = 3.8
    addSubview(favicon)
    accent = app.palette.accent
    observation = StateObservation(value: { [weak self] in self?.app.palette.accent }, changed: { [weak self] _ in
      guard let self else { return }
      self.accent = self.app.palette.accent
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let radius = Metrics.tabRowCornerRadius
    let path = Shapes.continuous(tileFrame, radius: radius)
    chip.frame = bounds
    chip.path = path
    chip.fillColor = NSColor.white.withAlphaComponent(dark ? 0.06 : 0.42).cgColor
    tint.frame = bounds
    tint.path = path
    // `favoriteTint`: the accent in Magic, else Main's color (the accent).
    tint.fillColor = accent.opacity(0.14).cgColor(in: appearance)
    emboss.update(rect: tileFrame, cornerRadius: radius, dark: dark, isOn: true)
    favicon.frame = CGRect(x: tileFrame.midX - 9, y: tileFrame.midY - 9, width: 18, height: 18)
  }
}
