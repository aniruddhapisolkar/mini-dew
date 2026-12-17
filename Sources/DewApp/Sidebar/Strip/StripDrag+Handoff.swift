import AppKit
import DewCore

/// Ownership handoff, release-boundary routing, session/time preservation and hover-split cleanup for `StripDrag`.
@MainActor
extension StripDrag {
  struct HandoffAssessment {
    var windowPoint: CGPoint?
    var outsideWindow = false
    var overWorkspaceDrop = false
    var overRail = false
    var overExternalWorkspace = false
    var overExternalPage = false
    var overAllPagesHome = false
    var intoPage = false

    var wantsPageHandoff: Bool {
      !overAllPagesHome && (intoPage || outsideWindow || overWorkspaceDrop || overRail || overExternalWorkspace || overExternalPage)
    }

    var wantsFolderHandoff: Bool {
      outsideWindow || overWorkspaceDrop || overRail || overExternalWorkspace
    }

    var wantsDividerHandoff: Bool {
      outsideWindow
    }
  }

  /// Evaluates whether `point` (strip space) belongs to an external owner (`DragController`) or the strip.
  /// Uncovered eligible pane/attach cards win even inside the drawer's 40 pt travel margin (2026-12-06).
  func assessHandoff(at point: CGPoint, lifted: Lifted, app: AppState) -> HandoffAssessment {
    // (The All Pages source row as it shows now: a release may be the first event since the list moved it.)
    refreshAllPagesHome()
    var result = HandoffAssessment()
    if let space, let content = space.window?.contentView {
      let p = space.convert(point, to: nil)
      let wp = CGPoint(x: p.x, y: content.bounds.height - p.y)
      result.windowPoint = wp
      result.outsideWindow = wp.x < 0 || wp.y < 0 || wp.x > content.bounds.width || wp.y > content.bounds.height
    }
    // The open choices sit outside the strip's band. Their approach and buttons take the drag over the page (2026-12-07).
    if !result.outsideWindow, pageOffer(at: point) != nil { return result }
    result.overWorkspaceDrop = result.windowPoint.map { app.workspaceRow.isStripWorkspaceDropTarget(atWindowTopLeft: $0) } ?? false
    result.overRail = result.windowPoint.map { app.dragController.strip?.railContains(windowTopLeft: $0) == true } ?? false
    result.overExternalWorkspace = result.windowPoint.map { app.sidebar.dropFrames.pageDropWorkspace(at: $0) != nil } ?? false

    let inVisibleDrawer = drawerRect?.contains(point) == true
    let overDrawer = drawerRect.map { $0.insetBy(dx: -8, dy: -8).contains(point) } ?? false
    // A drawer's row goes into neutral page content below the drawer only: taken up and across to the strip, it passes
    // beside the drawer on its way. At the bottom this mirrors upward.
    let besideDrawer = drawerRect.map {
      point.x > $0.minX - 40 && point.x < $0.maxX + 40 && (atBottom ? point.y >= $0.minY : point.y <= $0.maxY)
    } ?? false
    // Uncovered eligible pane/attach cards win outside the actual visible strip and drawer (including inside the 40 pt
    // drawer corridor and the 4 pt card gap, 2026-12-06).
    let inVisibleStrip = !result.outsideWindow && stripRect.contains(point)
    if atBottom {
      result.intoPage = lifted.from == .drawer
        ? point.y < min(stripRect.minY, drawerRect?.minY ?? 0) - Self.intoPageDistance
        : point.y < stripRect.minY - Self.intoPageDistance && !overDrawer && !besideDrawer
    } else {
      result.intoPage = lifted.from == .drawer
        ? point.y > max(stripRect.maxY, drawerRect?.maxY ?? 0) + Self.intoPageDistance
        : point.y > stripRect.maxY + Self.intoPageDistance && !overDrawer && !besideDrawer
    }
    let overAllPagesHome = !result.outsideWindow && !inVisibleDrawer
      && (allPagesHome.map { $0.armed && $0.rowRect.contains(point) } ?? false)
    result.overAllPagesHome = overAllPagesHome
    if !inVisibleStrip, !inVisibleDrawer, !overAllPagesHome, let wp = result.windowPoint, case .page(let page) = lifted.dragged {
      result.overExternalPage = Self.hitsExternalPageTarget(page, atWindowTopLeft: wp, app: app)
    }
    return result
  }

  /// Transfers a local strip drag to `DragController`, carrying the frozen `carriedSession` and original `pickedUpAt`
  /// timestamp, and clearing local targets once before handoff (2026-12-06).
  func transferToSharedDrag(_ assessment: HandoffAssessment, lifted: Lifted, app: AppState, trackCurrentEvent: Bool) -> Bool {
    guard !refusedHandOff, !app.sidebar.isDragging else { return false }
    var attempted = false
    switch lifted.dragged {
    case .page(let page) where assessment.wantsPageHandoff:
      attempted = true
      clearTarget()
      let adoptHover = openedHover && app.rightPanel.showHover && app.rightPanel.showing
      if adoptHover { openedHover = false } else { closeHoverSplit(app) }
      app.dragController.beginTabDrag(page, adoptingHoverSplit: adoptHover, existingSession: carriedSession,
                                      startedAt: pickedUpAt, trackCurrentEvent: trackCurrentEvent, fromStrip: true)
    case .folder(let folder) where assessment.wantsFolderHandoff:
      attempted = true
      clearTarget()
      app.dragController.beginFolderDrag(folder, existingSession: carriedSession, startedAt: pickedUpAt,
                                         trackCurrentEvent: trackCurrentEvent, fromStrip: true)
    case .divider(let divider) where assessment.wantsDividerHandoff:
      attempted = true
      clearTarget()
      app.dragController.beginDividerDrag(divider, existingSession: carriedSession, startedAt: pickedUpAt,
                                          trackCurrentEvent: trackCurrentEvent, fromStrip: true)
    default:
      return false
    }
    guard attempted else { return false }
    // Refused (a page or folder the shared drag doesn't take): still the strip's, tracked here.
    guard app.sidebar.tabDrag != nil else {
      refusedHandOff = true
      openHoverSplit(app)
      return false
    }
    handedOff = true
    onClearStuckExclusion?()
    leaveStripPickup()
    return true
  }

  /// Reclaims a handed-off strip drag from `DragController`, preserving the window's right panel (hover split or
  /// auxiliary view), `carriedSession` and `pickedUpAt` (2026-12-07).
  func reclaimFromSharedDrag(app: AppState) {
    let keepHover = app.sidebar.tabDrag?.openedSplitScreenForDrag == true
    if keepHover {
      app.sidebar.tabDrag?.openedSplitScreenForDrag = false
      openedHover = true
    }
    app.dragController.finish(preservingPanel: true)
    handedOff = false
    onClearStuckExclusion?()
    carriedSession?.leaveTargets()
    app.layout.isDraggingSidebarItem = true
    if !keepHover { openHoverSplit(app) }
  }

  /// Release-only local -> shared transfer: when mouse-up crosses onto an external target (workspace tile, rail, pane
  /// card, exterior or neutral page), hands off with the frozen session and commits once through `DragController` (2026-12-06).
  func commitExternalHandoffOnRelease(app: AppState) -> Bool {
    guard let lifted, !handedOff, !lifted.external, !lifted.favorite else { return false }
    let assessment = assessHandoff(at: pointer, lifted: lifted, app: app)
    guard let wp = assessment.windowPoint,
          transferToSharedDrag(assessment, lifted: lifted, app: app, trackCurrentEvent: false) else { return false }
    app.dragController.commitAt(windowPoint: wp, outside: assessment.outsideWindow)
    return true
  }

  /// Track the first return event even when its original pill no longer receives `mouseDragged` (2026-12-07).
  func reclaimAndTrack(atWindowTopLeft point: CGPoint, outside: Bool, app: AppState) -> Bool {
    guard let local = sharedReturnPoint(point, outside: outside, app: app) else { return false }
    moveLifted(to: local, app: app)
    return true
  }

  /// Release-only shared -> local transfer: when mouse-up on a strip-origin handed-off drag lands back on the visible
  /// strip or drawer, reclaims ownership and commits once locally (2026-12-06).
  func reclaimAndCommitOnRelease(atWindowTopLeft point: CGPoint, outside: Bool, app: AppState) -> Bool {
    guard let local = sharedReturnPoint(point, outside: outside, app: app) else { return false }
    reclaimFromSharedDrag(app: app)
    _ = ended(app: app, at: local)
    return true
  }

  private func sharedReturnPoint(_ point: CGPoint, outside: Bool, app: AppState) -> CGPoint? {
    guard let lifted, !lifted.external, handedOff, app.sidebar.tabDrag != nil,
          let space, let content = space.window?.contentView else { return nil }
    let local = space.convert(NSPoint(x: point.x, y: content.bounds.height - point.y), from: nil)
    let assessment = assessHandoff(at: local, lifted: lifted, app: app)
    guard backOnStrip(local, outsideWindow: outside, overWorkspaceDrop: assessment.overWorkspaceDrop,
                      overRail: assessment.overRail, overExternalPage: assessment.overExternalPage,
                      overAllPagesHome: assessment.overAllPagesHome) else { return nil }
    return local
  }
}
