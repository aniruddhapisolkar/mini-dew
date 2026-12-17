import CoreGraphics

/// Frames of the main window's regions, computed once per layout pass.
///
/// "Hole" = the rounded clip through which a page shows; "content" = the page view's frame. They differ while a floating
/// top bar is revealed: its band covers the page's top without resizing it.
///
/// Floating sidebar as a popover (the page is not clipped at the sidebar's edge, so the card's left edge never jumps
/// to the sidebar's): revealed (edge hover, the override key, ⌘S in
/// focus mode, a drag or popover holding it open), it is a panel of its own over the page card, which stays where it was.
/// The panel sits `floatingSidebarInset` inside the window's top, left and bottom edges, `sidebarWidth` wide, with its
/// own header row (stoplights, sidebar toggle, clean-up, Lazy Search) in line with the top bar's. It is laid out while
/// hidden too: the sidebar stays mounted and hiding moves it past the window's edge (`SidebarContainer`), so one move
/// carries everything in it.
///
/// The top bar strip (y = shift … shift + `topBarHeight`) is always laid out: hiding the top bar (auto-hide / focus
/// mode) only fades out its URL row and lets the page start at the top margin. The left segment (stoplights, sidebar
/// toggle, clean-up, Lazy Search) stays over a visible sidebar, which keeps starting below the strip; with the sidebar
/// hidden too, the page hole masks it out, so nothing shows until the top-edge reveal.
///
/// Unified top bar (the URL row doesn't sit on the frame): while
/// the top bar shows, each "card" is its page hole plus a toolbar band above it, starting at the top margin. The URL
/// row sits on the main card's band, colored like the page's top, so the bar and the page read as one piece.
public struct ShellGeometry: Equatable, Sendable {
  public struct Input: Equatable, Sendable {
    public var windowSize: CGSize
    /// Saved sidebar width (180…350).
    public var sidebarWidth: CGFloat
    /// Sidebar docked (pushes content) vs floating (a panel over the page).
    public var sidebarDocked: Bool
    /// Sidebar currently shown (docked, or floating + revealed).
    public var sidebarVisible: Bool
    /// Top bar docked (content starts below it) vs floating (focus mode / auto-hide).
    public var topBarDocked: Bool
    /// Top bar currently shown (`LayoutState.currentShowTopBar`): always when docked, while revealed when floating.
    public var topBarVisible: Bool
    /// Split-screen/side-view width (0 = closed).
    public var rightPanelWidth: CGFloat
    /// Right panel shown as an overlay over the main card (drag-to-split hover mode).
    public var rightPanelOverlay: Bool
    /// Full screen + focus mode: no margins, no radii.
    public var edgeToEdge: Bool
    public var topBarShift: CGFloat
    /// The window's own corner radius (16 pt on macOS 26+, 10 pt before); the cards are concentric with it.
    public var windowCornerRadius: CGFloat
    /// The sidebar is on the window's right edge (`SidebarPlacement.right`): everything about it mirrored, the split
    /// screen's side card between the main card and it.
    public var sidebarOnRight: Bool
    /// The sidebar is a strip across the window's top (`SidebarPlacement.top`): docked, it takes the window's top and
    /// everything under it moves down; floating, a panel over the page's top. The column rects are still laid out, unused.
    public var stripAtTop: Bool
    /// The strip across the window's bottom (`SidebarPlacement.bottom`), the top's mirror: docked, it takes the window's
    /// bottom and the cards end above it; floating, a panel over the page's bottom. The title row stays at the top.
    public var stripAtBottom: Bool
    /// With the strip docked: the workspaces and favorites in a rail down the window's left (the workspace column,
    /// Classic sidebar on); off, they're at the strip's start.
    public var stripRail: Bool

    public init(windowSize: CGSize, sidebarWidth: CGFloat, sidebarDocked: Bool, sidebarVisible: Bool, topBarDocked: Bool = true,
                topBarVisible: Bool = true, rightPanelWidth: CGFloat = 0, rightPanelOverlay: Bool = false, edgeToEdge: Bool = false,
                topBarShift: CGFloat = 0, windowCornerRadius: CGFloat = ShellGeometry.defaultWindowCornerRadius,
                sidebarOnRight: Bool = false, stripAtTop: Bool = false, stripAtBottom: Bool = false, stripRail: Bool = false) {
      self.windowSize = windowSize; self.sidebarWidth = sidebarWidth; self.sidebarDocked = sidebarDocked
      self.sidebarVisible = sidebarVisible; self.topBarDocked = topBarDocked; self.topBarVisible = topBarVisible
      self.rightPanelWidth = rightPanelWidth; self.rightPanelOverlay = rightPanelOverlay; self.edgeToEdge = edgeToEdge
      self.topBarShift = topBarShift; self.windowCornerRadius = windowCornerRadius; self.sidebarOnRight = sidebarOnRight
      self.stripAtTop = stripAtTop; self.stripAtBottom = stripAtBottom; self.stripRail = stripRail
    }
  }

  public static let topBarHeight: CGFloat = Metrics.topBarHeight
  /// The slim toolbar band for a strip placement (top or bottom): 30 pt row, 3 pt above and below.
  public static let stripToolbarBand: CGFloat = 36
  /// The gap between a strip and the cards: the column placements' margin so every side keeps one gutter in every
  /// state (2026-12-07).
  public static let stripCardGap: CGFloat = margin
  /// The title row with a strip (top or bottom): the margin plus the 36 pt slim band.
  public static let stripTopBarHeight: CGFloat = stripToolbarBand + stripCardGap
  /// The sidebar's strip across the top or bottom: its pills 30 pt, 7 pt above and below.
  public static let stripHeight: CGFloat = 44
  /// The rail down the left beside a docked top strip: the workspace tiles' column (44 pt) and its margins.
  public static let railWidth: CGFloat = 60
  public static let margin: CGFloat = 8
  public static let handleColumn: CGFloat = 8
  /// macOS 26+ window corner radius (the app reads the real one, `WindowCorners`).
  public static let defaultWindowCornerRadius: CGFloat = 16
  /// Floor for the cards' radius: 8 pt, kept where the window's corner is small (10 pt before macOS 26).
  public static let minimumCornerRadius: CGFloat = 8
  /// Added to the strictly concentric radius, deliberately: 16 − 8 = 8 pt reads as too sharp next to the window's
  /// 16 pt corner, and 11 pt looked best of 8 / 11 / 14 mock-ups. The frame band thins slightly at the corner.
  public static let cornerSoftening: CGFloat = 3
  /// The floating sidebar's panel keeps this far from the window's top, left and bottom edges: half the cards' margin, so
  /// it stands out past the page card's edges.
  public static let floatingSidebarInset: CGFloat = 4

  /// Apple's concentric rule for a rounded shape nested in another: inner radius = outer radius − inset (the same
  /// curve), so the gap between the two stays even around the corner; `minimum` keeps small corners from vanishing.
  public static func concentricRadius(outer: CGFloat, inset: CGFloat, minimum: CGFloat = minimumCornerRadius) -> CGFloat {
    max(outer - inset, minimum)
  }

  /// A card's radius: concentric with the window's corners, softened (16 − 8 + 3 = 11 pt on macOS 26+; the r8 floor
  /// before).
  public static func cardCornerRadius(windowCornerRadius: CGFloat) -> CGFloat {
    max(concentricRadius(outer: windowCornerRadius, inset: margin, minimum: 0) + cornerSoftening, minimumCornerRadius)
  }

  /// The floating sidebar panel's radius, by the cards' rule at its own inset (16 − 4 + 3 = 15 pt on macOS 26+).
  public static func floatingSidebarCornerRadius(windowCornerRadius: CGFloat) -> CGFloat {
    max(concentricRadius(outer: windowCornerRadius, inset: floatingSidebarInset, minimum: 0) + cornerSoftening, minimumCornerRadius)
  }

  /// The floating sidebar panel's right edge in the window, for a sidebar `sidebarWidth` wide (the edge-hover hide test).
  public static func floatingSidebarPanelMaxX(sidebarWidth: CGFloat) -> CGFloat {
    floatingSidebarInset + sidebarWidth
  }

  /// `x` (window coordinates, from the left) as the distance in from the sidebar's own edge of the window: itself for a
  /// sidebar on the left, from the right edge for one on the right. The edge reveal, the floating panel's reach and the
  /// list's column test it as they always did on the left.
  public static func inFromSidebarEdge(_ x: CGFloat, windowWidth: CGFloat, sidebarOnRight: Bool) -> CGFloat {
    sidebarOnRight ? windowWidth - x : x
  }

  /// Whether `x` is over the floating panel of a sidebar `sidebarWidth` wide, or the gap between it and its edge of the
  /// window (tooltips under it, the list's column).
  public static func isOverFloatingSidebar(_ x: CGFloat, windowWidth: CGFloat, sidebarWidth: CGFloat, sidebarOnRight: Bool) -> Bool {
    inFromSidebarEdge(x, windowWidth: windowWidth, sidebarOnRight: sidebarOnRight) <= floatingSidebarPanelMaxX(sidebarWidth: sidebarWidth)
  }

  /// The page's own radius inside a card, which sits 1 pt inside the card's outline (`PaneCard`). Also used for the
  /// video Picture-in-Picture window, so it looks like the page it came from.
  public static let cardOutlineInset: CGFloat = 1
  public static func pageCornerRadius(windowCornerRadius: CGFloat) -> CGFloat {
    cardCornerRadius(windowCornerRadius: windowCornerRadius) - cardOutlineInset
  }

  /// A page card's clip, `inset` inside its outline (`PaneCard`), and its page's frame in the clip's coordinates, shrunk
  /// by the inset on each side: exactly the clip when the page doesn't extend under a floating top bar (it was 1 pt left /
  /// up of it, which left a 1 pt blank strip on the right and bottom edges). Finite for any card, even one narrower than
  /// its outline (`CGRect.insetWithin`).
  public static func cardClip(card: CGRect, content: CGRect, inset: CGFloat) -> (clip: CGRect, content: CGRect) {
    let clip = card.insetWithin(dx: inset, dy: inset)
    return (clip, CGRect(x: content.minX - clip.minX + inset, y: content.minY - clip.minY + inset,
                         width: max(0, content.width - 2 * inset), height: max(0, content.height - 2 * inset)))
  }

  public var input: Input
  public var margin: CGFloat
  public var cornerRadius: CGFloat
  /// Top bar strip (always full width, always laid out; what shows in it: `showsTopBarLeftSegment`,
  /// `showsTopBarMainSegment`).
  public var topBar: CGRect
  /// Width of the top bar's left segment (sidebar width when the docked sidebar is visible, else its intrinsic width).
  public var topBarLeftSegmentWidth: CGFloat?
  /// A sidebar on the right, docked and shown: the width of its buttons' segment heading its column at the strip's right
  /// end (its width). Nil otherwise: on the left, or a right sidebar hidden or floating, whose buttons end the right-hand
  /// cluster on the rightmost card's band.
  public var topBarSidebarSegmentWidth: CGFloat?
  /// A sidebar on the right, docked and shown: its buttons' segment heads its column (with the top bar or without it).
  public var showsTopBarSidebarSegment: Bool
  /// Where the cards end on the right: the window's width, or the left edge of a docked right sidebar's column plus the
  /// margin it keeps inside it (`SideCardHost` slides the side card out under it there).
  public var cardsMaxX: CGFloat
  /// The strip at the top or bottom (`Input.stripAtTop`, `stripAtBottom`): where it is when shown, docked or the
  /// floating panel (laid out while hidden too: it waits past the window's edge); nil with a column.
  public var strip: CGRect?
  /// The strip is the bottom one (`Input.stripAtBottom`): it hides below the window and its drawers open upward.
  public var stripAtBottom: Bool { input.stripAtBottom && !input.stripAtTop }
  /// Where the cards start under the title row's top (the column margin `m`): `TopBar.rowTop`.
  public var topBarCardGap: CGFloat
  public var dockedStrip: CGRect
  public var floatingStrip: CGRect
  /// The strip is on screen.
  public var stripShown: Bool
  /// The rail down the left under a docked strip (the workspace tiles, then the applets); laid out while hidden too
  /// (it waits past the window's left edge); nil without one.
  public var rail: CGRect?
  /// The left segment (stoplights, sidebar toggle, clean-up, Command Line, Lazy Search) shows: with the top bar, and over a visible
  /// docked sidebar while the top bar is hidden (it heads the sidebar column). The floating sidebar's panel has its own.
  public var showsTopBarLeftSegment: Bool
  /// A strip at the top is on screen (docked or revealed) and has the window's stoplights.
  public var topBarStoplightsInStrip: Bool
  /// With a strip the title row's left segment is the stoplights alone: the sidebar's buttons are in the strip.
  public var topBarLeftLightsOnly: Bool
  /// A strip on screen, docked or revealed from its edge, has the title row's right-hand buttons too (focus mode,
  /// downloads, the side page's and the person's own, `ButtonLayout.Place.topBar`), so the slim row keeps the page's title
  /// pill alone; in focus mode the strip brought in from its edge still has focus mode's button to leave it by. Hidden,
  /// the title row has them: they never go with the strip.
  public var stripHoldsTopBarButtons: Bool
  /// The URL row (back/forward, title pill, focus mode, Dew Agent, downloads, split screen) shows: only with the top bar.
  public var showsTopBarMainSegment: Bool
  /// The shown top bar floats over the page (revealed from auto-hide / focus mode): the cards' toolbar bands cover the
  /// page's top instead of pushing it down.
  public var topBarOverlaysPage: Bool
  /// Sidebar column: always starts below the top bar strip (its left segment heads it); inside `sidebarPanel` when floating.
  public var sidebar: CGRect
  /// The floating sidebar's panel (its header row, then the `sidebar` column), over the page card when shown; laid out
  /// while hidden too (moved past the window's edge by `SidebarContainer`); nil while the sidebar is docked.
  public var sidebarPanel: CGRect?
  /// Both placements, whichever is current: the docked column on the frame, and the floating panel with its column
  /// (`SidebarContainer` keeps drawing the one it had on screen while it slides out).
  public var dockedSidebarColumn: CGRect
  public var floatingSidebarPanel: CGRect
  public var floatingSidebarColumn: CGRect
  /// `sidebarPanel`'s corner radius (kept edge to edge too: the panel floats over the page).
  public var sidebarPanelCornerRadius: CGFloat { Self.floatingSidebarCornerRadius(windowCornerRadius: input.windowCornerRadius) }
  /// The floating panel is on screen: it covers the strip's left segment, which the top bar keeps only for its width.
  public var sidebarPanelShown: Bool { sidebarPanel != nil && input.sidebarVisible }
  /// Where the page shows (below the toolbar band).
  public var mainHole: CGRect
  public var mainContent: CGRect
  /// The main card: `mainHole` plus the toolbar band above it (the same rect while the top bar is hidden).
  public var mainCard: CGRect
  public var sideHole: CGRect?
  public var sideContent: CGRect?
  public var sideCard: CGRect?
  /// Height of the toolbar band at the top of each card (0 while the top bar is hidden).
  public var toolbarBand: CGFloat
  /// The 4×40 split-screen handle, centered vertically in its gutter.
  public var handle: CGRect

  public init(_ input: Input) {
    self.input = input
    let w = input.windowSize.width, h = input.windowSize.height
    let m: CGFloat = input.edgeToEdge ? 0 : Self.margin
    margin = m
    cornerRadius = input.edgeToEdge ? 0 : Self.cardCornerRadius(windowCornerRadius: input.windowCornerRadius)
    // A docked strip at the top takes the window's top: the top bar and everything under it start below it. One at the
    // bottom takes the window's bottom: the cards end above it, and the title row stays at the top.
    let atTop = input.stripAtTop
    let atBottom = input.stripAtBottom && !atTop
    let stripMode = atTop || atBottom
    // Top and bottom strips keep the column placements' margin (`m`) on every side in every state: bar shown, bar
    // hidden, Side page open or closed, in and out of full screen (2026-12-07). The slim title row keeps its 36 pt band.
    let cardGap = m
    let topGap = m
    let barH = stripMode ? Self.stripToolbarBand + m : Self.topBarHeight
    topBarCardGap = topGap
    let stripDockedShown = atTop && input.sidebarDocked && input.sidebarVisible
    let stripInset: CGFloat = stripDockedShown ? Self.stripHeight : 0
    // The floating strip, revealed from the top edge, comes with the top bar right under it, never over it (one reveal at
    // the top, not two): the bar and the cards' bands move down past the panel while it's out; the page
    // doesn't move, so they cover its top as a revealed floating bar does.
    let stripFloatingShown = atTop && !input.sidebarDocked && input.sidebarVisible
    let stripOverlay: CGFloat = stripFloatingShown ? Self.floatingSidebarInset + Self.stripHeight : 0
    let barShift = input.topBarShift + stripInset
    let contentTop: CGFloat = input.topBarDocked ? barH + barShift : topGap + stripInset
    let holeTop: CGFloat = input.topBarDocked ? contentTop + stripOverlay
      : (input.topBarVisible ? barH + barShift + stripOverlay : topGap + stripInset)
    topBar = CGRect(x: 0, y: barShift + stripOverlay, width: w, height: barH)
    // A column down the window (left or right), docked and shown; never with a strip.
    let dockedSidebarShown = !stripMode && input.sidebarDocked && input.sidebarVisible
    let onRight = input.sidebarOnRight && !stripMode
    // On the right the left segment holds the stoplights alone; the toggle and Ask Dew head the right column (2026-12-07).
    topBarLeftSegmentWidth = dockedSidebarShown && !onRight ? input.sidebarWidth : nil
    topBarSidebarSegmentWidth = dockedSidebarShown && onRight ? input.sidebarWidth : nil
    let topBarShown = input.topBarDocked || input.topBarVisible
    showsTopBarMainSegment = topBarShown
    // With a strip the sidebar's buttons are in it, so the title row's left segment is the stoplights alone: at the
    // bottom always, at the top only while the strip is off screen (a bar shown without it); a shown top strip has them.
    showsTopBarLeftSegment = atTop ? topBarShown && !input.sidebarVisible : topBarShown || (dockedSidebarShown && !onRight)
    topBarStoplightsInStrip = atTop && input.sidebarVisible
    topBarLeftLightsOnly = stripMode
    stripHoldsTopBarButtons = stripMode && input.sidebarVisible
    showsTopBarSidebarSegment = onRight && dockedSidebarShown
    topBarOverlaysPage = (!input.topBarDocked && input.topBarVisible) || (topBarShown && stripFloatingShown)

    // A docked top bar takes everything under it down with it below a full-screen menu bar, at the same size: the bottom
    // runs past the window's edge until the menu bar goes, rather than the pages resizing each time it shows. A floating
    // bar moves alone over the page.
    let windowBottom = h + (input.topBarDocked ? input.topBarShift : 0)
    let sidebarW = input.sidebarWidth
    let sidebarTop = topBar.maxY
    // On the right, each rect is the left one's mirror image across the window.
    let dockedX: CGFloat = onRight ? w - sidebarW : 0
    dockedSidebarColumn = CGRect(x: dockedX, y: sidebarTop, width: sidebarW, height: max(0, windowBottom - sidebarTop))
    // Below a full-screen menu bar's shift like the strip; its header row stays in line with the top bar's.
    let inset = Self.floatingSidebarInset
    let panelX: CGFloat = onRight ? w - Self.floatingSidebarPanelMaxX(sidebarWidth: sidebarW) : inset
    floatingSidebarPanel = CGRect(x: panelX, y: topBar.minY + inset, width: Self.floatingSidebarPanelMaxX(sidebarWidth: sidebarW) - inset,
                                  height: max(0, windowBottom - topBar.minY - 2 * inset))
    floatingSidebarColumn = CGRect(x: panelX, y: sidebarTop, width: sidebarW, height: max(0, floatingSidebarPanel.maxY - sidebarTop))
    sidebarPanel = input.sidebarDocked || stripMode ? nil : floatingSidebarPanel
    sidebar = input.sidebarDocked ? dockedSidebarColumn : floatingSidebarColumn

    // The strip: docked across the window's top (below a full-screen menu bar's shift), or floating as a panel over the
    // page's top, 4 pt in; at the bottom, the same against the window's bottom edge (a full-screen menu bar doesn't move
    // it). The rail beside a docked one when the workspace column is on.
    if atBottom {
      dockedStrip = CGRect(x: 0, y: h - Self.stripHeight, width: w, height: Self.stripHeight)
      floatingStrip = CGRect(x: inset, y: h - inset - Self.stripHeight, width: max(0, w - 2 * inset), height: Self.stripHeight)
    } else {
      let stripTop = input.topBarShift
      dockedStrip = CGRect(x: 0, y: stripTop, width: w, height: Self.stripHeight)
      floatingStrip = CGRect(x: inset, y: stripTop + inset, width: max(0, w - 2 * inset), height: Self.stripHeight)
    }
    strip = stripMode ? (input.sidebarDocked ? dockedStrip : floatingStrip) : nil
    stripShown = stripMode && input.sidebarVisible
    let stripBottomDockedShown = atBottom && input.sidebarDocked && input.sidebarVisible
    // Laid out whenever the workspace column is on (it slides out with a docked strip, `SidebarStrip`); it moves
    // the cards only while the strip is docked and shown. At the bottom it runs from under the title row to the strip.
    if stripMode && input.stripRail {
      let railTop = atBottom ? topBar.maxY : dockedStrip.maxY
      let railBottom = atBottom ? dockedStrip.minY : windowBottom
      rail = CGRect(x: 0, y: railTop, width: Self.railWidth, height: max(0, railBottom - railTop))
    } else {
      rail = nil
    }

    // Only a docked sidebar moves the page cards; the floating one's panel lies over them. `right` is where the window's
    // right edge is for the cards: the window's, or the docked right sidebar's left edge (its column keeps the gap to
    // the card inside it, as the left one does).
    let railShown = (stripDockedShown || stripBottomDockedShown) && input.stripRail
    let holeLeft: CGFloat = dockedSidebarShown && !onRight ? sidebarW : railShown ? Self.railWidth : m
    let right: CGFloat = dockedSidebarShown && onRight ? w - sidebarW + m : w
    cardsMaxX = right
    // Above a docked bottom strip, the strip's gap; else the margin.
    let bottom = stripBottomDockedShown ? dockedStrip.minY - cardGap : windowBottom - m

    // The cards start at the top margin under a shown top bar; the band fills the strip's height below that margin.
    // Under a revealed floating strip, never below the page's own top: the bar brought down under it over a docked page
    // reaches up to it (the page's view is laid out from the card, and starting under it moved the page). Elsewhere as
    // ever (a full-screen menu bar's shift moves a revealed floating bar's card with it).
    let cardTop: CGFloat = topBarShown ? (stripFloatingShown ? min(topBar.minY + topGap, contentTop) : topBar.minY + topGap) : holeTop
    toolbarBand = holeTop - cardTop

    // Never past the main card's left edge (plus the handle's gutter): the side card can't cover the docked sidebar, even
    // for a width that doesn't fit the window (`RightPanelState.fitToWindow()` keeps it to the window's share).
    let rightW = min(input.rightPanelWidth, max(0, right - holeLeft - Self.handleColumn))
    let splitShrinksMain = rightW > 0 && !input.rightPanelOverlay
    let mainRight = splitShrinksMain ? right - rightW - Self.handleColumn : right - m
    mainContent = CGRect(x: holeLeft, y: contentTop, width: max(0, mainRight - holeLeft), height: max(0, bottom - contentTop))
    mainHole = CGRect(x: holeLeft, y: holeTop, width: max(0, mainRight - holeLeft), height: max(0, bottom - holeTop))
    mainCard = CGRect(x: holeLeft, y: cardTop, width: mainHole.width, height: max(0, bottom - cardTop))

    if rightW > 0 {
      let side = CGRect(x: right - rightW, y: holeTop, width: max(0, rightW - m), height: max(0, bottom - holeTop))
      sideHole = side
      sideContent = CGRect(x: side.minX, y: contentTop, width: side.width, height: max(0, bottom - contentTop))
      sideCard = CGRect(x: side.minX, y: cardTop, width: side.width, height: max(0, bottom - cardTop))
    } else {
      sideHole = nil
      sideContent = nil
      sideCard = nil
    }

    let gutterX = splitShrinksMain ? mainRight : right - m
    let handleX = gutterX + 2
    let midY = mainHole.midY
    handle = CGRect(x: handleX, y: midY - 20, width: 4, height: 40)

    // The docked column's resize edge: 8 pt across its inner edge on the left; on the right, inside the column's own
    // gap to the card, so it covers none of the page (its scrollbar). A closed split leaves this edge to the sidebar.
    if dockedSidebarShown {
      let top = topBar.maxY
      let edge = onRight
        ? CGRect(x: dockedSidebarColumn.minX, y: top, width: Self.handleColumn, height: max(0, h - top))
        : CGRect(x: dockedSidebarColumn.maxX - 4, y: top, width: 8, height: max(0, h - top))
      sidebarResizeEdge = edge
      let band = handle.insetBy(dx: 0, dy: -6)
      sidebarResizeGap = !onRight && edge.intersects(handle) ? band.minY...band.maxY : nil
    } else {
      sidebarResizeEdge = nil
      sidebarResizeGap = nil
    }
  }

  /// The docked sidebar's resize edge (`SidebarResizeDivider`), nil without a docked shown column.
  public var sidebarResizeEdge: CGRect?
  /// The rows of `sidebarResizeEdge` (window y) it leaves to the split screen's handle, nil when they don't meet.
  public var sidebarResizeGap: ClosedRange<CGFloat>?

  /// The parts of the resize edge that take the pointer.
  public var sidebarResizeHitAreas: [CGRect] {
    guard let edge = sidebarResizeEdge else { return [] }
    guard let gap = sidebarResizeGap else { return [edge] }
    return [CGRect(x: edge.minX, y: edge.minY, width: edge.width, height: max(0, gap.lowerBound - edge.minY)),
            CGRect(x: edge.minX, y: gap.upperBound, width: edge.width, height: max(0, edge.maxY - gap.upperBound))]
      .filter { $0.height > 0 }
  }
}

public extension ShellGeometry {
  /// Peek's button column: 36 pt buttons (an icon; its name and key show in a tooltip), 8 pt apart.
  static let peekButtonSize = CGSize(width: 36, height: 36)
  static let peekButtonSpacing: CGFloat = 8
  static let peekButtonCount = 4
  /// Behind a Peek the page card shrinks by one more gutter on every side, so the gutter around it doubles; the Peek
  /// stands where the card's top and bottom were, flush with it as it was, a gutter from the window's edges. It's 82 %
  /// of the shrunk card's width, centered, an equal strip each side.
  static let peekWidthShare: CGFloat = 0.82

  /// `rect`, a page card, as it's cut back behind a Peek: one gutter in on every side (its page stays put).
  static func peekShrunk(_ rect: CGRect) -> CGRect { rect.insetWithin(dx: margin, dy: margin) }

  /// Peek: the link's page in a card centered over the page card it was opened from, its
  /// buttons in a column in the strip on its right, at its top. The strips are at least wide enough for the column.
  var peek: (card: CGRect, buttons: CGRect) { peek(over: mainCard) }

  /// Peek over `pageCard`: the main card, or the split screen's side card when the link came from its page.
  func peek(over pageCard: CGRect) -> (card: CGRect, buttons: CGRect) { Self.peek(over: pageCard) }

  /// Peek over `pageCard`, in any window (a mini-window's page card too), with `buttons` in its column (a mini-window's
  /// Peek has 2: close and pop out).
  static func peek(over pageCard: CGRect, buttons: Int = peekButtonCount) -> (card: CGRect, buttons: CGRect) {
    let column = peekButtonSize.width
    let buttonsHeight = CGFloat(buttons) * peekButtonSize.height + CGFloat(max(0, buttons - 1)) * peekButtonSpacing
    let page = peekShrunk(pageCard)
    let strip = max(column + 2 * margin, (page.width * (1 - peekWidthShare) / 2).rounded())
    let card = CGRect(x: page.minX + strip, y: pageCard.minY, width: max(0, page.width - 2 * strip), height: pageCard.height)
    return (card, CGRect(x: card.maxX + margin, y: card.minY + margin, width: column, height: buttonsHeight))
  }

  /// What Peek blurs behind it in the root: the main card, shrunk, not the sidebar. The split screen's side card draws its
  /// own blur in its host, so it slides with the card (`SideCardHost`); only the hover-mode drop target, a card the root
  /// draws over the main one, is blurred here.
  var peekBlurred: [CGRect] {
    ([mainCard] + (input.rightPanelOverlay ? sideCard.map { [$0] } ?? [] : [])).map(Self.peekShrunk)
  }
}

extension ShellGeometry.Input {
  /// The main window's input from the layout state (`RootView`): sidebar shown when `showLeftPanel` or held open by a
  /// drag / popover; top bar docked unless floating (focus mode / "Always show top bar" off, or a hidden strip at the
  /// top: `LayoutState.topBarFloating`), shown per
  /// `currentShowTopBar`.
  /// - Parameters:
  ///   - sidebarWidth: live resize width, if a resize drag is in progress (else `savedLeftPanelWidth`).
  ///   - hasNotch: the screen has a notch (menu-bar shift amount).
  @MainActor
  public init(layout: LayoutState, windowSize: CGSize, sidebarWidth: CGFloat? = nil, rightPanelWidth: CGFloat = 0,
              rightPanelOverlay: Bool = false, edgeToEdge: Bool = false, hasNotch: Bool = false, stripRail: Bool = true) {
    self.init(windowSize: windowSize,
              sidebarWidth: sidebarWidth ?? layout.savedLeftPanelWidth,
              sidebarDocked: !layout.leftPanelFloatingEnabled,
              sidebarVisible: layout.sidebarVisible,
              topBarDocked: !layout.topBarFloating,
              topBarVisible: layout.currentShowTopBar,
              rightPanelWidth: rightPanelWidth,
              rightPanelOverlay: rightPanelOverlay,
              edgeToEdge: edgeToEdge,
              topBarShift: layout.shiftTopBarAmount(hasNotch: hasNotch),
              windowCornerRadius: layout.windowCornerRadius,
              sidebarOnRight: layout.sidebarOnRight,
              stripAtTop: layout.sidebarPlacement == .top,
              stripAtBottom: layout.sidebarPlacement == .bottom,
              stripRail: stripRail)
  }
}

public extension CGRect {
  /// `insetBy(dx:dy:)` for a card or its page: a rect too small for the inset ends as a line or point at its center rather
  /// than `CGRect.null`, whose origin is infinite. A page card can be laid out narrower than its 1 pt outline (no room
  /// beside a side panel that doesn't fit, `testSideCardNeverCoversTheDockedSidebar`); its clip as `CGRect.null` put the
  /// page and everything framed from it at x = −∞, and the page's engine window was given a frame AppKit refuses with an
  /// exception, which ended the app (a window dragged to its smallest).
  func insetWithin(dx: CGFloat, dy: CGFloat) -> CGRect {
    let width = size.width - 2 * dx, height = size.height - 2 * dy
    return CGRect(x: width >= 0 ? minX + dx : midX, y: height >= 0 ? minY + dy : midY,
                  width: max(0, width), height: max(0, height))
  }
}
