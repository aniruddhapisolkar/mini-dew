import AppKit
import DewCore

/// The column between workspaces, as desktop Spaces: the current column is the real one (`live`: the sidebar puts the
/// column's views, favorites to the list, in it; its table never laid out again while it moves); the neighbors (two each
/// way) are live, read-only previews (`WorkspaceColumnPreview`) that wait just outside the column, laid out and drawn,
/// clipped away. Each waits in a `Slot` over the column, moved aside by its layer only (AppKit never draws a view it
/// counts as outside its ancestors).
/// A swipe only moves two layers (Core Animation transforms): nothing is built, laid out or drawn per trackpad packet,
/// and nothing is ever rendered into a bitmap. A missing preview is built at idle, one per run-loop turn, never during
/// a press, a drag, a swipe or the row's drip.
///
/// Its frame is the column's (the swipe's pitch is its width + 8, `WorkspaceSwipeState.pitch`). The controller's swipe
/// state (`WorkspaceSwipeState`) talks to it.
@MainActor
final class WorkspaceSwipeView: NSView {
  weak var swipe: WorkspaceSwipeState?
  private let app: AppState
  /// The real column: the sidebar adds the column's views here, in this view's coordinates.
  let live = LiveColumn()
  /// Clips the waiting neighbors away (they sit at ± one column and more).
  private let viewport = Viewport()
  /// Carries the neighbors across with the fingers.
  private let strip = Flipped()
  /// The neighbors' previews, by workspace, at their offset from the current one (−2…2; 0 is the current workspace's,
  /// hidden behind the real column unless it stands in for it, `cover`).
  private var previews: [UUID: WorkspaceColumnPreview] = [:]
  private var offsets: [UUID: Int] = [:]
  /// While the window is live-resized (a drag of its edge, or setup's growth into the browser, which AppKit animates as
  /// one), the previews keep their size: a new height rebuilds a preview's rows, and on each frame of the motion that was
  /// most of the frame's work for columns no one sees (a frame missed the display's refresh, so the window moved in steps
  /// half as many). They take the view's size at idle after it (`viewDidEndLiveResize`), or when a swipe begins first
  /// (`begin`). Each preview's own size is what's compared: one built during the resize has that moment's, even when the
  /// window ends at the height it started from.
  private var previewResize: DispatchWorkItem?
  /// After a live resize ends, the wait before the previews take its size: past the motion's last frames and what runs as
  /// it lands.
  private static let previewResizeDelay: TimeInterval = 0.25
  /// A preview has another size than the view's (it waits for a live resize to end).
  private var previewsNeedSize: Bool { previews.values.contains { $0.size != bounds.size } }
  private var warmup: DispatchWorkItem?
  private var handingOff = false
  private var lastFrame: CFTimeInterval = 0
  private(set) var maxFrameGap: CFTimeInterval = 0
  private var maxTrackingFrameGap: CFTimeInterval = 0
  private var samplingMotion = false
  private var motionSampleLastFrame: CFTimeInterval = 0
  private(set) var maxMovingFrameGap: CFTimeInterval = 0
  private(set) var motionUpdates = 0
  private(set) var tableLayoutsDuringMotion = 0
  private var initialLayouts = 0
  private var displayLink: CADisplayLink?
  private var observation: StateObservation?
  private var scheme: ColorScheme?
  /// The neighbors that should be waiting (`neighbors`), kept by `sync` from the observation: `layout()` places the
  /// previews from these only.
  private var wanted: [Int: Workspace] = [:]
  var isCompositing: Bool { layer?.masksToBounds == true }
  var liveIsHidden: Bool { live.isHidden }
  /// A landed workspace's preview standing in for the real column until its list shows that workspace (a quick next swipe,
  /// or a click, ended the hand-over before it had).
  private var cover: (id: UUID, host: WorkspaceColumnPreview)?
  var isCovered: Bool { cover != nil }
  override var isFlipped: Bool { true }

  init(app: AppState, swipe: WorkspaceSwipeState) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("swipeView.init", launchTally) }
    self.app = app
    self.swipe = swipe
    super.init(frame: .zero)
    wantsLayer = true
    clipsToBounds = false
    live.wantsLayer = true
    live.clipsToBounds = false
    addSubview(live)
    viewport.wantsLayer = true
    viewport.clipsToBounds = true
    viewport.layer?.masksToBounds = true
    addSubview(viewport)
    strip.wantsLayer = true
    strip.clipsToBounds = false
    viewport.addSubview(strip)
    // The neighbors follow the current workspace and the list; the previews take a new look (light / dark) at once.
    wanted = neighbors
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.app.workspaceRow.isOn
      _ = self.app.currentWorkspace?.id
      _ = self.app.library.visibleWorkspacesInThisWindow.map(\.id)
      _ = self.app.palette.resolvedColorScheme
    }, changed: { [weak self] _ in self?.sync() })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `WorkspaceSwipeCarousel.dismantleNSView`: the swipe ends with the view.
  func uninstall() {
    observation?.cancel()
    swipe?.end()
  }

  /// `canWarm`: no build during a press, a drag, a swipe, or the row opening or closing.
  private var canWarm: Bool {
    let row: WorkspaceRowController = app.workspaceRow
    return !row.pointerPressed && !app.sidebar.isDragging && !row.swipe.isActive && (row.state.phase == .hidden || row.state.phase == .open)
  }

  /// Offsets from the current workspace to the ones that should be waiting. 0: the current workspace's own preview, parked
  /// out of sight behind the real column; after a switch it is the one just left, so a switch builds one preview, not two.
  private var neighbors: [Int: Workspace] {
    guard app.workspaceRow.isOn, let current = app.currentWorkspace else { return [:] }
    // Where a swipe steps: every workspace with a tile, Junk drawer and Agents too (`visibleWorkspacesInThisWindow`).
    let list = app.library.visibleWorkspacesInThisWindow
    guard let index = list.firstIndex(of: current) else { return [:] }
    var wanted: [Int: Workspace] = [:]
    for k in [-2, -1, 0, 1, 2] where list.indices.contains(index + k) { wanted[k] = list[index + k] }
    return wanted
  }

  private func sync() {
    wanted = neighbors
    let scheme = app.palette.resolvedColorScheme
    if self.scheme != scheme {
      self.scheme = scheme
      for preview in previews.values { preview.needsLayout = true; preview.refresh() }
    }
    if swipe?.isActive != true { placePreviews() }
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("swipeView.layout", launchTally) }
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    live.frame = bounds
    viewport.frame = bounds
    strip.frame = viewport.bounds
    CATransaction.commit()
    if let main = window as? MainWindow, main.isResizingDivider, previewsNeedSize {
      main.onDividerRelease(self) { $0.schedulePreviewResize() }
    } else if !inLiveResize, previewsNeedSize {
      previewResize?.cancel()
      previewResize = nil
      // A new height shows a different number of pages.
      for preview in previews.values where preview.size != bounds.size { preview.size = bounds.size }
    }
    if swipe?.isActive != true { placePreviews() }
  }

  override func viewDidEndLiveResize() {
    super.viewDidEndLiveResize()
    schedulePreviewResize()
  }

  private func schedulePreviewResize() {
    guard previewsNeedSize else { return }
    previewResize?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.previewResize = nil
      self.needsLayout = true
    }
    previewResize = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewResizeDelay, execute: work)
  }

  /// A swipe begins while the previews wait for a resize's size: they take it now, their rows built again before its first
  /// frame, so none shows the pages of another height.
  private func catchUpPreviewSize() {
    guard !bounds.isEmpty, previewsNeedSize else { return }
    previewResize?.cancel()
    previewResize = nil
    for preview in previews.values where preview.size != bounds.size {
      preview.size = bounds.size
      preview.refresh()
    }
  }

  /// Each neighbor at its offset (at ± one column the swipe brings it in); the ones no longer needed go, the missing ones
  /// are built at idle.
  private func placePreviews() {
    let wanted = self.wanted
    var next: [UUID: Int] = [:]
    for (k, workspace) in wanted { next[workspace.id] = k }
    if let cover { next[cover.id] = 0 }
    for (id, preview) in previews where next[id] == nil {
      Slot.remove(preview)
      previews[id] = nil
    }
    offsets = next
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (id, preview) in previews {
      let k = offsets[id] ?? 0
      place(preview, at: k)
      preview.isHidden = k == 0 && cover?.id != id
    }
    CATransaction.commit()
    if previews.count < wanted.count { scheduleWarmup() }
  }

  private func scheduleWarmup(after delay: TimeInterval = 0.25) {
    warmup?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.warmOne() }
    warmup = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// One missing neighbor, nearest first; then the next on a later turn.
  private func warmOne() {
    guard !bounds.isEmpty, window != nil else { return }
    guard swipe?.isActive != true, canWarm else { scheduleWarmup(); return }
    let wanted = neighbors
    // The next ones first, then the current one's (the next switch's "just left"), then the far ones.
    func rank(_ k: Int) -> Int { k == 0 ? 1 : abs(k) == 1 ? 0 : 2 }
    guard let pick = wanted.filter({ previews[$0.value.id] == nil }).min(by: { rank($0.key) < rank($1.key) }) else { return }
    build(pick.value, at: pick.key)
    if wanted.contains(where: { previews[$0.value.id] == nil }) { scheduleWarmup(after: 0.05) }
  }

  @discardableResult
  private func build(_ workspace: Workspace, at k: Int) -> WorkspaceColumnPreview? {
    let started = CACurrentMediaTime()
    SwitchCost.count("preview.build")
    let preview = WorkspaceColumnPreview(app: app, workspace: workspace, size: bounds.size)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let slot = Slot(preview)
    strip.addSubview(slot)
    place(preview, at: k)
    preview.isHidden = k == 0 && cover?.id != workspace.id
    // Built while a swipe is under way (the fingers head its way): on screen, so its rows observe.
    if displayLink != nil { preview.rowsLive = true }
    preview.layoutSubtreeIfNeeded()
    CATransaction.commit()
    previews[workspace.id] = preview
    offsets[workspace.id] = k
    SwitchCost.add("layout.preview", ms: (CACurrentMediaTime() - started) * 1000)
    return preview
  }

  // MARK: Test hooks (WorkspaceSwipe.swift's, for UIWorkspaceRowTests)

  /// Test only (`UIRowWakeTests.swift`; never read by the app): the previews this column should have are all
  /// built, none is left to go, and none waits to be built again or for its observation, nor does the column's own: the
  /// warm-up (the nearest after 0.25 s, the rest 0.05 s apart, the parked current one after the nearest) and the
  /// refreshes it leaves have run. Read from what's built, so nothing is kept for it on the build path.
  var previewsSettledForTesting: Bool {
    guard observation?.pendingForTesting != true else { return false }
    var ids = Set(neighbors.values.map(\.id))
    if let cover { ids.insert(cover.id) }
    // A preview waiting for a live resize's size is not settled either.
    return Set(previews.keys) == ids && previews.values.allSatisfy { $0.settledForTesting } && !previewsNeedSize
  }


  /// Test only (renders both): how far the current workspace's parked preview differs from the real column, as the
  /// share of compared pixels that differ visibly (any channel off by more than 40 of 255), over the column's top
  /// `height` points; nil without a parked preview. Both images are written next to the E2E's temp files for a look.
  func debugPreviewMismatch(height: CGFloat) -> Double? {
    guard let id = offsets.first(where: { $0.value == 0 })?.key, let parked = previews[id] else { return nil }
    let wasHidden = parked.isHidden
    parked.isHidden = false
    defer { parked.isHidden = wasHidden }
    // Its rows as a swipe would show them (draw-only rows read again as their preview comes on screen).
    let wasLive = parked.rowsLive
    parked.rowsLive = true
    defer { parked.rowsLive = wasLive }
    let rect = CGRect(x: 0, y: 0, width: bounds.width, height: min(height, bounds.height))
    func render(_ view: NSView) -> CGImage? {
      view.layoutSubtreeIfNeeded()
      guard let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
      view.cacheDisplay(in: rect, to: rep)
      return rep.cgImage
    }
    guard let a = render(live), let b = render(parked) else { return nil }
    for (name, image) in [("live", a), ("preview", b)] {
      let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wsrow-preview-check-\(name).png")
      try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    }
    let w = Int(rect.width), h = Int(rect.height)
    func pixels(_ image: CGImage) -> [UInt8] {
      var data = [UInt8](repeating: 0, count: w * h * 4)
      data.withUnsafeMutableBytes { bytes in
        let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      }
      return data
    }
    let pa = pixels(a), pb = pixels(b)
    var differing = 0
    for i in stride(from: 0, to: pa.count, by: 4) {
      if (0..<4).contains(where: { abs(Int(pa[i + $0]) - Int(pb[i + $0])) > 40 }) { differing += 1 }
    }
    return Double(differing) / Double(max(1, w * h))
  }

  /// Test only: the rows `id`'s preview shows, and whether it draws an empty drop area; nil without a preview.
  func debugPreviewRows(of id: UUID) -> (rows: [SidebarRow], drawsEmptyArea: Bool)? {
    previews[id].map { ($0.rowsForTesting, $0.drawsEmptyAreaForTesting) }
  }

  /// The current workspace's own preview is built, parked behind the real column (tests).
  var currentPreviewBuilt: Bool { offsets.contains { $0.value == 0 && previews[$0.key] != nil } }
  /// The workspace whose preview waits `k` columns from the current one (tests).
  func debugPreviewID(at k: Int) -> UUID? { offsets.first { $0.value == k }?.key }
  /// Test only: whether the line of the preview waiting `k` columns from the current one starts with the pin (nil
  /// without that preview, or with no line laid out in it). The previews' views take no anchors (`previewIdentifier`).
  func debugPreviewLineHasPin(at k: Int) -> Bool? {
    guard let id = offsets.first(where: { $0.value == k })?.key, let preview = previews[id] else { return nil }
    func lines(_ view: NSView) -> [WorkspaceColumnPreview.ActionsPreview] {
      view.subviews.flatMap { sub -> [WorkspaceColumnPreview.ActionsPreview] in
        guard !sub.isHidden else { return [] }
        return (sub as? WorkspaceColumnPreview.ActionsPreview).map { [$0] } ?? lines(sub)
      }
    }
    preview.layoutSubtreeIfNeeded()
    let found = lines(preview)
    return found.isEmpty ? nil : found.contains(where: \.startsWithPinForTesting)
  }

  /// Test only: the size the preview `k` columns from the current one has its rows for; nil without that preview.
  func debugPreviewSize(at k: Int) -> CGSize? {
    offsets.first(where: { $0.value == k }).flatMap { previews[$0.key]?.size }
  }

  /// Test only: builds the preview `k` columns from the current one again, now, as warm-up does (`build`), and gives it
  /// `size`: a preview built during a live resize, at a height on the way. False without a neighbor there.
  @discardableResult
  func debugBuildPreview(at k: Int, size: CGSize) -> Bool {
    guard let workspace = wanted[k] else { return false }
    if let old = previews[workspace.id] { Slot.remove(old) }
    previews[workspace.id] = nil
    guard let preview = build(workspace, at: k) else { return false }
    preview.size = size
    preview.refresh()
    return true
  }

  /// Test only: the rows of the preview `k` columns from the current one, top to bottom, as it built them
  /// (`WorkspaceColumnPreview.rowKindForTesting`); nil without that preview.
  func debugPreviewRows(at k: Int) -> [String]? {
    guard let id = offsets.first(where: { $0.value == k })?.key, let preview = previews[id] else { return nil }
    return preview.rowKindsForTesting
  }

  /// The UI regression rejects a blank neighbor: the next one's preview has drawn something (test only: it renders it).
  var nextPreviewHasInk: Bool {
    guard let id = offsets.first(where: { $0.value == 1 })?.key, let previewHost = previews[id],
          let rep = previewHost.bitmapImageRepForCachingDisplay(in: previewHost.bounds) else { return false }
    // Its rows as a swipe would show them (draw-only rows read again as their preview comes on screen).
    let wasLive = previewHost.rowsLive
    previewHost.rowsLive = true
    defer { previewHost.rowsLive = wasLive }
    previewHost.layoutSubtreeIfNeeded()
    previewHost.cacheDisplay(in: previewHost.bounds, to: rep)
    guard let image = rep.cgImage else { return false }
    var pixels = [UInt8](repeating: 0, count: 32 * 32 * 4)
    return pixels.withUnsafeMutableBytes { bytes in
      guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 32, bitsPerComponent: 8,
        bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
      let values = bytes.bindMemory(to: UInt8.self)
      return stride(from: 3, to: values.count, by: 4).filter { values[$0] > 16 }.count > 5
    }
  }

  func begin(previous: Workspace?, next: Workspace?) {
    warmup?.cancel()
    catchUpPreviewSize()
    layoutSubtreeIfNeeded()
    // The neighbors as of now: a swipe caught on its way switches workspace and begins again in the same turn, before
    // the observation (`sync`) has caught up, which placed the old workspace's neighbors (Home where Reading belonged).
    wanted = neighbors
    placePreviews()
    // The previews the swipe can bring on screen (every neighbor, and a landed one standing in) read what they show now
    // and observe while it runs (their draw-only rows wait off screen without observing), laid out before the first
    // frame moves.
    for (id, preview) in previews where offsets[id] != 0 || cover?.id == id {
      preview.rowsLive = true
      preview.layoutSubtreeIfNeeded()
    }
    // A neighbor not built yet (a swipe right after a switch) is built once the fingers head its way, once (never per
    // packet), so a swipe the other way never pays for it.
    pending = [-1: previous, 1: next].compactMapValues { workspace in
      workspace.flatMap { previews[$0.id] == nil ? $0 : nil }
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // The moving column stays inside the sidebar's column.
    layer?.masksToBounds = true
    CATransaction.commit()
    initialLayouts = SidebarCellCounters.layouts
    motionUpdates = 0
    maxFrameGap = 0
    maxTrackingFrameGap = 0
    handingOff = false
    lastFrame = 0
    let link = displayLink(target: SwipeDisplayLink(self), selector: #selector(SwipeDisplayLink.tick(_:)))
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  /// Neighbors this swipe still lacks, by side.
  private var pending: [Int: Workspace] = [:]

  func move(to x: CGFloat) {
    if x != 0, let workspace = pending.removeValue(forKey: x > 0 ? -1 : 1) { build(workspace, at: x > 0 ? -1 : 1) }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let t = CATransform3DMakeTranslation(x, 0, 0)
    strip.layer?.transform = t
    live.layer?.transform = t
    CATransaction.commit()
    motionUpdates += 1
    ShellPerfCounters.touch()
  }

  /// The synthetic progress test samples continuous movement separately from its deliberate stationary hold.
  func beginMotionSample() {
    maxMovingFrameGap = 0
    motionSampleLastFrame = 0
    samplingMotion = true
  }

  func endMotionSample() { samplingMotion = false }

  fileprivate func frameTick(_ link: CADisplayLink) {
    if samplingMotion {
      if motionSampleLastFrame > 0 { maxMovingFrameGap = max(maxMovingFrameGap, link.timestamp - motionSampleLastFrame) }
      motionSampleLastFrame = link.timestamp
    }
    if lastFrame > 0 {
      let gap = link.timestamp - lastFrame
      maxFrameGap = max(maxFrameGap, gap)
      if !handingOff { maxTrackingFrameGap = max(maxTrackingFrameGap, gap) }
    }
    lastFrame = link.timestamp
  }

  /// A caught swipe switched away from `workspace` with the column on screen (`WorkspaceRowController.switchCaught`): its
  /// preview, beside the column now, slides away as the swipe goes on and keeps what it showed (`leftInSwipe`).
  func holdLeftColumn(_ workspace: Workspace) {
    guard let preview = previews[workspace.id], offsets[workspace.id] != 0, preview.rowsLive else { return }
    preview.leftInSwipe = true
  }

  /// Landed: the neighbor's preview stays where the fingers left it, filling the column, while the real column (now one
  /// column off to the side, clipped away, still drawing) switches to that workspace out of sight.
  func land(previous: Bool) {
    handingOff = true
    move(to: (previous ? 1 : -1) * (bounds.width + 8))
  }

  /// The landed workspace's preview (in the column now, as the swipe left it) stays over the real column, in place.
  func coverLive(with workspace: Workspace) {
    guard let preview = previews[workspace.id] ?? build(workspace, at: 0) else { return }
    cover = (workspace.id, preview)
    // On screen in the column's place: its rows observe until it's taken away, and show what its workspace has now (a
    // swipe back to the column just left: held while it slid away, `leftInSwipe`).
    preview.rowsLive = true
    preview.leftInSwipe = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    preview.isHidden = false
    live.isHidden = true
    CATransaction.commit()
  }

  /// The real column shows again (one transaction); the stand-in waits as a neighbor if it's one now (parked out of sight
  /// if it's the current one's), or goes.
  func uncover(_ id: UUID) {
    guard let cover, cover.id == id else { return }
    self.cover = nil
    // Off screen again, unless a swipe under way shows it (its end takes it off then).
    if displayLink == nil { cover.host.rowsLive = false }
    let k = neighbors.first(where: { $0.value.id == id })?.key
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    live.isHidden = false
    if let k {
      offsets[id] = k
      place(cover.host, at: k)
      cover.host.isHidden = k == 0
    } else {
      Slot.remove(cover.host)
      previews[id] = nil
      offsets[id] = nil
    }
    CATransaction.commit()
  }

  func prepareLive() {
    live.layoutSubtreeIfNeeded()
    live.displayIfNeeded()
  }

  func end() {
    displayLink?.invalidate()
    displayLink = nil
    tableLayoutsDuringMotion = SidebarCellCounters.layouts - initialLayouts
    live.layoutSubtreeIfNeeded()
    live.displayIfNeeded()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // One transaction: the real column back in place as the preview leaves.
    live.layer?.transform = CATransform3DIdentity
    strip.layer?.transform = CATransform3DIdentity
    layer?.masksToBounds = false
    live.isHidden = cover != nil
    CATransaction.commit()
    handingOff = false
    pending = [:]
    // As in `begin`: a landing switched workspace this turn; the old neighbors flashed for a few frames before.
    wanted = neighbors
    placePreviews()
    // Off screen again: their rows keep what they drew and stop observing, but a landed one standing in.
    for (id, preview) in previews where cover?.id != id { preview.rowsLive = false }
    // The missing one (the far one ahead) is built once things are quiet: not during the hand-over, and a quick next swipe
    // finds its neighbors already waiting.
    if offsets.contains(where: { previews[$0.key] == nil }) { scheduleWarmup(after: 0.25) }
  }

  /// A preview `k` columns from the current one (the swipe's pitch, `WorkspaceSwipeState.pitch`, is the column's width + 8).
  private func place(_ preview: WorkspaceColumnPreview, at k: Int) {
    guard let slot = preview.superview as? Slot else { return }
    // A deferred preview still pays for all its rows if its AppKit frame follows the divider.
    // Keep its old frame too, parked far enough away that even the wider neighbor stays offscreen.
    let held = (window as? MainWindow)?.isResizingDivider == true && swipe?.isActive != true && cover == nil
    slot.frame = held ? CGRect(origin: .zero, size: preview.size) : strip.bounds
    preview.frame = slot.bounds
    slot.offset = CGFloat(k) * (max(bounds.width, slot.bounds.width) + 8)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    if swipe?.isActive == true, bounds.contains(convert(point, from: superview)) { return self }
    let hit = super.hitTest(point)
    // The waiting neighbors never take the pointer.
    if let hit, hit === viewport || hit.isDescendant(of: viewport) { return nil }
    return hit
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  /// The real column's host: its layout passes are timed (`SwitchCost`), so the swipe chain's perf run reports
  /// the column's part. Its rows are in the accessibility tree whenever an assistive app first asks: AppKit asks
  /// each view for its elements at that request, so nothing needs reading ahead. Only the previews stay out
  /// (`WorkspaceColumnPreview`), and the column while a landed preview stands in for it (hidden).
  final class LiveColumn: NSView {
    override var isFlipped: Bool { true }
    override func layout() {
      let t0 = CACurrentMediaTime()
      super.layout()
      SwitchCost.add("layout.column", ms: (CACurrentMediaTime() - t0) * 1000)
    }
  }

  /// Clips the neighbors away and never takes the pointer.
  final class Viewport: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// Where a preview waits: framed over the column, and moved `offset` points aside by its layer's `sublayerTransform`
  /// alone. AppKit draws only views it counts as visible, from their frames: a preview framed beside the column (outside
  /// its ancestors' bounds) and brought in by the strip's transform was never drawn, so its labels (the workspace's name,
  /// Clear, New Page, the pages' titles) were blank while its icons (layer contents) showed (measured 19 Nov).
  /// Framed in the column, AppKit draws it, text and all, and keeps it drawn as it changes; Core
  /// Animation shows it aside, cut by the viewport. A view's own `transform` AppKit resets (to place its layer), its
  /// `sublayerTransform` it leaves.
  final class Slot: NSView {
    var offset: CGFloat = 0 { didSet { apply() } }

    init(_ preview: WorkspaceColumnPreview) {
      super.init(frame: .zero)
      wantsLayer = true
      clipsToBounds = false
      setAccessibilityElement(false)
      addSubview(preview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityChildren() -> [Any]? { [] }

    /// Again after AppKit placed the layer (a new frame, a new window), in case it set its transforms back.
    override func layout() {
      super.layout()
      apply()
    }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      apply()
    }

    private func apply() {
      let moved = CATransform3DMakeTranslation(offset, 0, 0)
      guard let layer, !CATransform3DEqualToTransform(layer.sublayerTransform, moved) else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.sublayerTransform = moved
      CATransaction.commit()
    }

    /// The preview goes, and its slot with it.
    static func remove(_ preview: WorkspaceColumnPreview) {
      let slot = preview.superview as? Slot
      preview.removeFromSuperview()
      slot?.removeFromSuperview()
    }
  }
}

@MainActor
private final class SwipeDisplayLink: NSObject {
  weak var view: WorkspaceSwipeView?
  init(_ view: WorkspaceSwipeView) { self.view = view }
  @objc func tick(_ link: CADisplayLink) { view?.frameTick(link) }
}

/// A workspace's column as the sidebar would show it, read-only (WorkspaceSwipe.swift's `WorkspaceColumnPreview`,
/// `WorkspaceTitlePreview`, `WorkspaceActionsPreview` and `PreviewRow`): its favorites, its title, the actions row at rest, and
/// the page rows that fit, drawn with the list's own row views (`RowContent`) in the list's row heights. Never interactive:
/// no clicks, hovers, cursors or tooltips (it waits beside the column, over the page); never built past its size.
@MainActor
final class WorkspaceColumnPreview: NSView {
  private let app: AppState
  weak var workspace: Workspace?
  /// Another size shows another number of pages: the rows are built again just after the layout that set it, not inside it
  /// (building reads the workspace and makes the rows' observations).
  var size: CGSize { didSet { if size != oldValue { refreshSoon() } } }
  private var refreshQueued = false
  private var favorites: PreviewFavorites?
  private let title = TitlePreview()
  private let actions = ActionsPreview()
  private var rows: [NSView] = []
  private var observation: StateObservation?

  /// On screen (a swipe under way, or standing in for the column): its draw-only page rows observe their pages; off screen
  /// they keep what they drew (`TabRow.setPreviewLive`). Rows built while it's on screen observe at once.
  var rowsLive = false {
    didSet {
      guard rowsLive != oldValue else { return }
      for row in pageRows { row.setPreviewLive(rowsLive) }
      if !rowsLive { leftInSwipe = false }
    }
  }

  /// The column a caught swipe just left (`WorkspaceSwipeView.holdLeftColumn`), on screen as it slides away: it keeps what
  /// it showed until it's off screen or stands in for the column again, then shows what changed. The switch takes that
  /// workspace's unused New Page (`BrowserActions.windowDidLeave`), and an emptied Junk drawer's column put its drop area
  /// up in the page's place on its way out. Any other preview on screen (the one sliding in) shows its changes as they come.
  var leftInSwipe = false {
    didSet { if !leftInSwipe { showHeldRows() } }
  }

  /// Its rows changed while it slid away as the column just left (`leftInSwipe`).
  private var heldRows = false

  private func showHeldRows() {
    guard heldRows else { return }
    heldRows = false
    refresh()
  }

  /// Its page rows (plain, or in a folder's card).
  private var pageRows: [TabRow] { rows.compactMap { Self.pageRow($0) } }

  private static func pageRow(_ view: NSView) -> TabRow? { (view as? TabRow) ?? (view as? CardedTabRow)?.row }

  init(app: AppState, workspace: Workspace, size: CGSize) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("swipePreview.init", launchTally) }
    self.app = app
    self.workspace = workspace
    self.size = size
    super.init(frame: CGRect(origin: .zero, size: size))
    wantsLayer = true
    layer?.masksToBounds = true
    identifier = NSUserInterfaceItemIdentifier(E2EViewFrames.previewIdentifier)
    setAccessibilityElement(false)
    addSubview(title)
    addSubview(actions)
    // Built from what the observation read, its first reading and each change: the rows are built once per change.
    observation = StateObservation(value: { [weak self] in
      guard let self, let ws = self.workspace else { return Shown() }
      return Shown(self.app, ws)
    }, first: { [weak self] shown in self?.rebuild(shown) }, onChange: { [weak self] shown, _ in self?.stateChanged(shown) })
    DewSidebarSpacing.observe(self) { [weak self] in self?.refresh() }
  }

  private func stateChanged(_ given: Shown) {
    guard let workspace, rowsLive, leftInSwipe, workspace !== app.currentWorkspace else { return rebuild(given) }
    heldRows = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func resetCursorRects() {}
  override var acceptsFirstResponder: Bool { false }
  override func isAccessibilityElement() -> Bool { false }
  /// `.accessibilityHidden(true)`: nothing of it (the live rows' elements and ids) in the tree.
  override func accessibilityChildren() -> [Any]? { [] }

  /// Test only: the rows it built, top to bottom, as they were when it built them (`WorkspaceSwipeView.debugPreviewRows`).
  var rowKindsForTesting: [String] { zip(rowsBuilt, shown.looks).map { Self.rowKindForTesting($0, $1) } }

  /// Test only: a row as `rowKindsForTesting` gives it (`page:<id>`, `folder:<id>`, `line`, `new.<section>`,
  /// `header.<section>`, `other`), then ` sub` for a page drawn as a subpage and ` card:` with the card's ends
  /// (`t` top, `b` bottom, `-` neither). With `look` nil, as the row would be built now.
  @MainActor static func rowKindForTesting(_ row: SidebarRow, _ look: RowLook? = nil) -> String {
    let look = look ?? RowLook(row)
    var kind: String
    switch row.kind {
    case .tab(let tab, _): kind = "page:\(tab.id.uuidString)"
    case .folder(let folder): kind = "folder:\(folder.id.uuidString)"
    case .actions: kind = "line"
    case .createPage(let section): kind = "new.\(section.map { "\($0)" } ?? "")"
    case .header(let section): kind = "header.\(section)"
    default: kind = "other"
    }
    if look.subTab { kind += " sub" }
    if let card = look.card { kind += " card:" + (card.top ? "t" : "") + (card.bottom ? "b" : "") + (card.top || card.bottom ? "" : "-") }
    return kind
  }

  /// Test only: no rebuild queued and its observation not waiting to fire.
  var settledForTesting: Bool { !refreshQueued && !heldRows && observation?.pendingForTesting != true }

  private func refreshSoon() {
    guard !refreshQueued else { return }
    refreshQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self, self.refreshQueued else { return }
      self.refresh()
    }
  }

  /// What the preview's parts show, read in its observation (the rows are built from it again when it changes).
  private struct Shown: Equatable {
    var title = TitlePreview.Info()
    var actions = ActionsPreview.Info()
    /// The list's rows as its builder gives them: a pin that leaves the pages' order, a page moved to Side or a folder closed
    /// changes them, and the preview builds again. The page ids alone missed a pin that kept the order (Main's first
    /// page, or the page under the last pinned one): the preview drew it under the line until the switch's hand-off.
    var rows: [SidebarRow] = []
    /// What each of `rows` draws that isn't its identity (`SidebarRow`'s `==` compares ids only, which the list relies on
    /// to keep its row views): a page indented or out, a page joining or leaving a folder's card, kept the preview as
    /// it was until the hand-off.
    var looks: [RowLook] = []
    var showsFavorites = false
    var favorites: [UUID] = []
    var editsFavorites = false
    var pinnedSection = false
    var titleToList: CGFloat = 0
    /// Go to Junk drawer's keys, which its empty drop area's line names (and its height follows).
    var quickKeys: String?
    /// Its split and pane with the keyboard as they will be once it's current, for its rows and section titles.
    var look = PreviewLook()

    init() {}

    @MainActor init(_ app: AppState, _ ws: Workspace) {
      title = TitlePreview.Info(ws)
      actions = ActionsPreview.Info(app, ws)
      rows = SidebarRowsBuilder.rows(for: ws, drag: nil, hidesCreatePage: app.preferences.buttonLayout.hides(.newPageRow))
      looks = rows.map(RowLook.init)
      favorites = app.library.favorites(for: ws).map(\.id)
      // With none, nothing shows (the column's drop area comes in only for a drag).
      showsFavorites = app.actions.showsFavorites(in: ws) && !favorites.isEmpty
      editsFavorites = app.actions.editsFavorites(in: ws)
      // Classic sidebar: the fixed line, or the list's own line and `titleToList` (what that reads).
      // The Agents hub's list always has the list's own line, never the fixed one.
      pinnedSection = app.preferences.pinnedSectionEnabled || ws.isAgents
      if pinnedSection { titleToList = Sidebar.titleToList(of: ws) }
      if ws.isQuick { quickKeys = app.glyphs(.goToQuick) }
      look = PreviewLook(app, ws)
    }
  }

  /// What a preview row takes when it's built beyond its identity: a page's depth (a subpage's indent), a card's ends,
  /// a hub section's count. The row drew them as they were then (`content(for:)`), so they're compared too.
  struct RowLook: Equatable {
    var subTab = false
    var card: SidebarRow.CardEdges?
    var count: Int?

    @MainActor init(_ row: SidebarRow) {
      card = row.card
      switch row.kind {
      case .tab(let tab, _): subTab = AgentHub.drawsAsSubTab(tab, card: row.card)
      case .hubHeader(_, let n): count = n
      default: break
      }
    }
  }

  private var shown = Shown()

  /// The rows again (its height, or the color scheme).
  func refresh() { rebuild(nil) }

  /// The rows from `given`, what its observation just read (its pages changed), or read again.
  private func rebuild(_ given: Shown?) {
    refreshQueued = false
    heldRows = false
    guard let workspace else { return }
    shown = given ?? Shown(app, workspace)
    if shown.showsFavorites {
      let view = favorites ?? {
        let view = PreviewFavorites(app: app)
        addSubview(view, positioned: .below, relativeTo: title)
        favorites = view
        return view
      }()
      view.show(app.library.favorites(for: workspace), edits: shown.editsFavorites)
    } else {
      favorites?.removeFromSuperview()
      favorites = nil
    }
    title.show(shown.title)
    actions.show(shown.actions)
    // The views by their rows' ids: a row still there shows its new content in its view (`RowContent.view(reusing:)`,
    // which makes another when the kind of view changed: a page joining or leaving a folder's card), so only rows that
    // came or went get new views. Everything set on a row below is set again on a kept one.
    var kept = Dictionary(zip(rowsBuilt.map(\.id), rows), uniquingKeysWith: { first, _ in first })
    let before = rows
    rows = []
    let built = shown.rows.prefix(max(1, Int(size.height / RowSize.pitch) + 1))
    actions.isHidden = shown.pinnedSection
    for (index, row) in built.enumerated() {
      // The line drawn only (`WorkspaceActionsPreview`); "Drop here to lock" and an empty drop area (Junk drawer's, empty)
      // as the list's; a folder's drop area clear (`PreviewRow`: `Color.clear` at the row's pitch).
      let view: NSView
      let actionsTop = index == 0 || (index == 1 && { if case .header(.main) = built[0].kind { return true } else { return false } }())
      if case .actions = row.kind {
        view = ActionsPreviewRow(info: shown.actions, atTop: actionsTop)
      } else if case .pinDropArea(taken: false) = row.kind {
        // "Drop here to lock" as the list draws it (`PreviewRow`). The rows read here have no drag and no hover reveal, so
        // it isn't among them at rest (it shows only on hover or during a drag).
        view = PinDropArea(app: app, preview: true)
      } else if case .emptyDropArea(let section) = row.kind {
        // As the list draws it, with this workspace's line: an empty Junk drawer's says what it's for, and showed only once
        // the list took over from the preview.
        let area = EmptyDropArea(app: app, section: section, preview: true)
        area.workspace = workspace
        view = area
      } else {
        let previous = kept.removeValue(forKey: row.id)
        view = Self.content(for: row, atTop: index == 0, app: app)?.view(reusing: previous) ?? NSView()
        // Its New Page button reads this workspace's sections, not the shown one's (`CreatePageButtonView.workspace`).
        (view as? CreatePageRow)?.workspace = workspace
        // A section's title and a page row, one in a folder's card too, draw as they will once the workspace is current
        // (`\.sidebarPreview`, `PreviewLook`): no favorite over a page, its side page shown while the split screen will
        // show it, its pane with the keyboard, nothing hovered.
        (view as? SectionLabel)?.showPreview(shown.look)
        if let pageRow = Self.pageRow(view) {
          pageRow.previewLook = shown.look
          pageRow.isPreview = true
        }
      }
      view.setAccessibilityElement(false)
      if view.superview !== self { addSubview(view) }
      if rowsLive { Self.pageRow(view)?.setPreviewLive(true) }
      rows.append(view)
    }
    let shownNow = Set(rows.map(ObjectIdentifier.init))
    for view in before where !shownNow.contains(ObjectIdentifier(view)) { view.removeFromSuperview() }
    rowsBuilt = Array(built)
    needsLayout = true
  }

  private var rowsBuilt: [SidebarRow] = []
  /// Test only (`debugPreviewRows`).
  var rowsForTesting: [SidebarRow] { rowsBuilt }
  var drawsEmptyAreaForTesting: Bool { rows.contains { $0 is EmptyDropArea } }

  /// `TabListController.makeRowContent`; nil for the line (`ActionsPreviewRow`, drawn only) and the drop areas (their own
  /// views in `rebuild`, or clear).
  static func content(for row: SidebarRow, atTop: Bool, app: AppState) -> RowContent? {
    switch row.kind {
    case .actions, .pinDropArea, .emptyDropArea, .folderDropArea: return nil
    case .tab(let tab, let section):
      // The window's inputs as the list's page rows read them (`RowInputs`: the palette, the preferences, the drag),
      // not the palette and the preferences on each row: a palette write (Magic's New Page, ⌘T) woke every row of
      // the five previews, each tracking them itself. The same values from the same sources; a preview row reads none of
      // its pane parts (`isPreview`). Nil with `DEW_ROW_INPUTS_EACH=1`: it reads the window's, as before.
      var content = RowContent(app: app, kind: .page(tab, section, isSubTab: AgentHub.drawsAsSubTab(tab, card: row.card), card: row.card))
      content.inputs = RowInputs.of(app)
      // Draw-only: no pointer, tooltips, hover areas, or observations while off screen. `DEW_PREVIEW_ROWS_FULL=1`:
      // full rows, as before.
      content.drawOnly = !TabRow.previewRowsFull
      return content
    case .header(let section): return RowContent(app: app, kind: .sectionLabel(section, atTop: atTop))
    case .createPage(let section): return RowContent(app: app, kind: .createPage(section))
    // Drawn only, whatever `DEW_PREVIEW_ROWS_FULL` says: a full copy is a second row for the folder, which made its own
    // rename field, peek and icon picker from the list's state and took the keyboard or the key window from the real one's.
    case .folder(let folder):
      var content = RowContent(app: app, kind: .folder(folder, card: row.card))
      content.drawOnly = true
      return content
    case .divider(let divider, let folder):
      var content = RowContent(app: app, kind: .divider(divider, folder, card: row.card))
      content.drawOnly = true
      return content
    case .newChat: return RowContent(app: app, kind: .newChat)
    case .liveWall: return RowContent(app: app, kind: .liveWall)
    case let .hubHeader(section, count): return RowContent(app: app, kind: .hubHeader(section, count: count))
    }
  }

  /// `PreviewRow`'s heights: the list's (an empty drop area's, which wraps to the width: `emptyAreaHeight`).
  static func height(_ row: SidebarRow, atTop: Bool, followsHeader: Bool = false) -> CGFloat {
    let card = (row.card?.paddingTop ?? 0) + (row.card?.paddingBottom ?? 0)
    switch row.kind {
    case .header: return TabListRowMetrics.dividerHeight(atTop: atTop)
    case .actions: return TabListRowMetrics.actionsRowHeight(atTop: atTop, followsHeader: followsHeader)
    case .pinDropArea(taken: false): return TabListRowMetrics.pinDropAreaHeight(width: 0)
    case .pinDropArea: return RowSize.pitch
    case .tab, .folder: return RowSize.pitch + card
    case .createPage, .emptyDropArea: return RowSize.pitch
    case .folderDropArea: return RowSize.pitch + card
    case .divider: return FolderMetrics.dividerRowHeight + card
    case .newChat, .liveWall: return RowSize.pitch
    case .hubHeader: return TabListRowMetrics.dividerHeight(atTop: false)
    }
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("swipePreview.layout", launchTally) }
    super.layout()
    guard workspace != nil else { return }
    let width = bounds.width
    var y: CGFloat = 0
    // The favorites, 23 pt above the title (the row on: no tile to center on).
    if let favorites {
      let h = favorites.height(width: width)
      favorites.frame = CGRect(x: 0, y: y, width: width, height: h)
      y += h + Sidebar.favoritesToTitle
    }
    title.frame = CGRect(x: 0, y: y, width: width, height: RowSize.title)
    y += RowSize.title
    // With Classic sidebar on, as the column has it: 10 pt to the fixed line, in its row's height at the top (22 + 6);
    // otherwise the list draws its own line and the title keeps `titleToList` from the list.
    if shown.pinnedSection {
      y += shown.titleToList
    } else {
      y += Sidebar.titleToActions
      actions.frame = CGRect(x: 0, y: y, width: width, height: TabListRowMetrics.actionsHeight)
      y += TabListRowMetrics.actionsRowHeight(atTop: true)
    }
    // The rows at the column's width (the list's insets put them there).
    for (index, (view, row)) in zip(rows, rowsBuilt).enumerated() {
      let atTop = index == 0
      let followsHeader: Bool
      if case .actions = row.kind, index == 1, case .header(.main) = rowsBuilt[0].kind {
        followsHeader = true
      } else {
        followsHeader = false
      }
      let h = emptyAreaHeight(row, width: width) ?? Self.height(row, atTop: atTop, followsHeader: followsHeader)
      view.frame = CGRect(x: 0, y: y, width: width, height: h)
      y += h
    }
    // Read-only: no hover areas (they would answer the pointer while it waits beside the column). A draw-only page row has
    // none to take: the walk passes it by, and covers the other rows (folders, dividers, New Page) only.
    // `DEW_PREVIEW_ROWS_FULL=1`: every row walked, as before.
    Self.stripTracking(self)
  }

  /// An empty drop area at the list's height (`TabListController.rowHeight`): its line wrapped to the column's width.
  private func emptyAreaHeight(_ row: SidebarRow, width: CGFloat) -> CGFloat? {
    guard case .emptyDropArea(let section) = row.kind, let workspace else { return nil }
    return TabListRowMetrics.emptyDropAreaHeight(
      for: section, width: width, quick: workspace.isQuick && workspace.tabs.isEmpty, quickKeys: shown.quickKeys,
      explains: workspace.liveState.showsSections && !HintLook.sidebarOneAtATime)
  }

  private static func stripTracking(_ view: NSView) {
    if let row = view as? TabRow, !row.ownsTrackingAreas { return }
    for area in view.trackingAreas where area.owner !== nil { view.removeTrackingArea(area) }
    for sub in view.subviews { stripTracking(sub) }
  }

  // MARK: Pieces

  /// The favorites as `Favorites` draws them at rest, drawn only (`FavoritesSectionView` under `sidebarPreview`): no drop
  /// frame, test frames, tooltips, hover or drag. Each tile its favicon (18 pt, r3.8) on a light chip in the favorites'
  /// emboss; a free place's dashed "+". None yet: not shown (the column's drop area comes in only for a drag).
  final class PreviewFavorites: NSView {
    private let app: AppState
    /// The workspace's favorites and whether its set takes more, handed in by the preview (from its observation).
    private var favorites: [BrowserTab] = []
    private var edits = false
    private var shownOnce = false
    private var tiles: [(chip: CALayer, emboss: Emboss, favicon: Favicon)] = []
    private let dashes = StillShapeLayer()
    private let plus = StillLayer()

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      dashes.fillColor = nil
      dashes.lineWidth = 1
      dashes.lineDashPattern = [3, 3]
      for l in [dashes, plus] as [CALayer] { l.actions = ["path": NSNull(), "contents": NSNull(), "bounds": NSNull(), "position": NSNull()] }
      layer?.addSublayer(dashes)
      layer?.addSublayer(plus)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ favorites: [BrowserTab], edits: Bool) {
      self.favorites = favorites
      self.edits = edits
      shownOnce = true
      // A tile per favorite, each favicon on its page (here, not in layout: a favicon's observation starts as it's given one).
      while tiles.count > favorites.count {
        let gone = tiles.removeLast()
        gone.chip.removeFromSuperlayer(); gone.emboss.shadow.removeFromSuperlayer(); gone.emboss.light.removeFromSuperlayer()
        gone.favicon.removeFromSuperview()
      }
      while tiles.count < favorites.count {
        let chip = StillLayer()
        chip.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
        let emboss = Emboss()
        layer?.addSublayer(emboss.shadow)
        layer?.addSublayer(chip)
        layer?.addSublayer(emboss.light)
        let favicon = Favicon(app: app)
        favicon.size = 18
        favicon.cornerRadius = 3.8
        addSubview(favicon)
        tiles.append((chip, emboss, favicon))
      }
      for (tab, tile) in zip(favorites, tiles) where tile.favicon.tab !== tab { tile.favicon.tab = tab }
      needsLayout = true
    }

    /// `Favorites.height(width:)`.
    func height(width: CGFloat) -> CGFloat {
      guard shownOnce else { return 0 }
      let favorites = self.favorites
      if favorites.isEmpty { return 0 }
      let places = FavoriteGrid.places(favorites: favorites.count, limit: app.library.favoriteLimit,
                                          fitsFour: FavoriteGrid.fitsFourInARow(width: width))
      return FavoriteGrid.height(places: places, width: width)
    }

    override func layout() {
      super.layout()
      guard shownOnce else { return }
      // Drawn only: nothing in it ever fades on its own.
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      defer { CATransaction.commit() }
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let dark = ColorMath.isDark(appearance)
      let favorites = self.favorites
      let ink = NSColor.labelColor
      let width = bounds.width
      let places = FavoriteGrid.places(favorites: favorites.count, limit: app.library.favoriteLimit,
                                          fitsFour: FavoriteGrid.fitsFourInARow(width: width))
      let shownColumns = FavoriteGrid.shownColumns(width: width)
      let frames = FavoriteGrid.frames(places: places, width: width, shownColumns: shownColumns)
      let radius = Metrics.tabRowCornerRadius
      for (index, (_, tile)) in zip(favorites, tiles).enumerated() {
        let shown = index < frames.count && FavoriteGrid.isShown(place: index, places: places, shownColumns: shownColumns)
        tile.chip.isHidden = !shown
        tile.favicon.isHidden = !shown
        tile.emboss.update(rect: shown ? frames[index] : .zero, cornerRadius: radius, dark: dark, isOn: shown)
        guard shown else { continue }
        let frame = frames[index]
        Shapes.fill(tile.chip, frame, radius: radius)
        tile.chip.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.06 : 0.42).cgColor
        tile.favicon.frame = CGRect(x: frame.midX - 9, y: frame.midY - 9, width: 18, height: 18)
      }
      // A free place: the dashed "+" (13 pt, primary at 28 %), when this set can take more.
      let showPlus = places > favorites.count && edits
        && FavoriteGrid.isShown(place: favorites.count, places: places, shownColumns: shownColumns) && favorites.count < frames.count
      dashes.isHidden = !showPlus
      plus.isHidden = !showPlus
      if showPlus {
        let slot = frames[favorites.count]
        dashes.frame = bounds
        dashes.path = Shapes.continuous(slot.insetBy(dx: 0.5, dy: 0.5), radius: radius - 0.5)
        dashes.strokeColor = ink.opacity(0.2).cgColor(in: appearance)
        if let image = SymbolImages.image("plus", pointSize: 13, color: ink.opacity(0.28), appearance: appearance, scale: scale) {
          image.apply(to: plus)
          plus.bounds = CGRect(origin: .zero, size: image.size)
          plus.position = CGPoint(x: slot.midX, y: slot.midY)
        }
      }
    }
  }

  /// The title as `WorkspaceRowTitle` draws it at rest (the icon in the favicon column, then the name), without its
  /// controls.
  final class TitlePreview: NSView {
    /// What it draws, handed in by the preview (from its observation): `layout()` reads only this.
    struct Info: Equatable {
      var icon: WorkspaceIcon?
      var glyph: SpecialWorkspaceGlyph?
      var loaded: NSImage?
      var title = ""
      var isPrivate = false
      var incognitoIcon = false
      init() {}
      @MainActor init(_ ws: Workspace) {
        icon = ws.workspaceIcon
        glyph = SpecialWorkspaceGlyph.glyph(for: ws)
        loaded = WorkspaceIconImage.loadedImage(ws.workspaceIcon)
        title = ws.displayTitle
        isPrivate = ws.isPrivate
        incognitoIcon = Workspace.isIncognitoIcon(ws.icon)
      }
    }
    private var info = Info()
    func show(_ info: Info) {
      guard info != self.info else { return }
      self.info = info
      needsLayout = true
    }
    private let icon = StillLayer()
    private let hat = StillLayer()
    private let name = Label(labelWithString: "")

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      for l in [icon, hat] {
        l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(l)
      }
      name.lineBreakMode = .byTruncatingTail
      name.maximumNumberOfLines = 1
      addSubview(name)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
      super.layout()
      let ws = info
      guard let workspaceIcon = ws.icon else { return }
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let box = RowSize.workspaceTitleIcon
      let column = CGRect(x: Metrics.tabPadding, y: 0, width: RowSize.iconSlot, height: bounds.height)
      var x = column.maxX + WorkspaceRowTitle.nameGap
      hat.isHidden = !(ws.isPrivate && !ws.incognitoIcon)
      var hatInkMid: CGFloat?
      // The custom symbol at its 14 pt symbol size, sized by its font (`WorkspaceRowTitle`'s hat).
      if !hat.isHidden, let image = SymbolImages.image(DewSymbol.incognito.rawValue, pointSize: RowSize.symbol(14),
                                                      color: NSColor.labelColor.opacity(0.8), appearance: appearance, scale: scale) {
        image.apply(to: hat)
        hat.frame = CGRect(x: x, y: 0, width: image.size.width, height: image.size.height)
        hatInkMid = WorkspaceRowTitle.inkMiddle(image)
        x += image.size.width - 3 + WorkspaceRowTitle.nameGap
      }
      // The name's room less the HStack's 5 pt gap (`nameGap`) before its Spacer, cut as SwiftUI cuts
      // (`WorkspaceRowTitle`'s name).
      let room = max(0, bounds.width - Metrics.tabPadding - x - WorkspaceRowTitle.nameGap)
      name.attributedStringValue = TailCut.cut(ws.title, attributes: [
        .font: WorkspaceRowTitle.nameFont,
        .kern: 0.1,
        .foregroundColor: NSColor.labelColor.opacity(0.9),
        .paragraphStyle: WorkspaceRowTitle.clipping,
      ], width: room)
      let s = name.intrinsicContentSize
      name.frame = CGRect(x: x - 2, y: (bounds.height - ceil(s.height)) / 2, width: room + 4, height: ceil(s.height))
      // The hat's and the icon's ink on the name's middle line, as the title's (design rule S6).
      let line = WorkspaceRowTitle.middleLine(of: name)
      if let hatInkMid { hat.frame.origin.y = line - hatInkMid }
      if let drawn = WorkspaceIconImage.draw(workspaceIcon, glyph: ws.glyph, loaded: ws.loaded, color: nil, fontSize: RowSize.workspaceTitleSymbol,
                                            weight: .regular, box: box, imageCornerRadius: 4,
                                            maxGlyphWidth: RowSize.workspaceTitleGlyphWidth, appearance: appearance, scale: scale) {
        let w = max(box, drawn.frame.width)
        drawn.apply(to: icon)
        icon.contentsScale = scale
        let inkMid = WorkspaceRowTitle.inkMiddle(drawn)
        let top = WorkspaceRowTitle.iconBoxTop(drawn, inkMid: inkMid, on: line)
        var place = drawn.frame.offsetBy(dx: column.midX - w / 2 + (w - box) / 2, dy: top)
        // A symbol: its own frame centered in the column (`SidebarIconView(ignoreSizeForIcons:)`).
        if let x = drawn.ownWidthMinX(centeredOn: column.midX) { place.origin.x = x }
        icon.frame = place
      }
    }
  }

  /// The workspace's actions row at rest (`WorkspaceActionsRow`: the hairline, Tidy's broom, Clear), drawn only.
  /// The list's line as a preview row (`PreviewRow`'s `.actions`): the line drawn only, in its row's height, the room
  /// above it when it isn't the first row.
  final class ActionsPreviewRow: NSView {
    private let line = ActionsPreview()
    private let atTop: Bool

    init(info: ActionsPreview.Info, atTop: Bool) {
      self.atTop = atTop
      super.init(frame: .zero)
      line.show(info)
      addSubview(line)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
      super.layout()
      let barH = TabListRowMetrics.actionsHeight
      line.frame = CGRect(x: 0, y: atTop ? 0 : max(0, bounds.height - TabListRowMetrics.actionsRoomBelow - barH),
                          width: bounds.width, height: barH)
    }
  }

  final class ActionsPreview: NSView {
    /// What it draws, handed in by the preview (from its observation): `layout()` reads only this.
    struct Info: Equatable {
      var showsTidy = false
      var canTidy = false
      var canClear = false
      /// Pinned pages above the line: it starts with the pin, as the list's does (`WorkspaceActions`' `pagesAbove`).
      var pagesAbove = false
      init() {}
      @MainActor init(_ app: AppState, _ workspace: Workspace) {
        pagesAbove = app.preferences.pinnedSectionEnabled && PinnedSection.isShown(in: workspace)
        // Junk drawer's broom is Organize.
        let tidy = AppExtras.sidebar?.tidy(workspace, app: app)
        showsTidy = tidy != nil
        canTidy = tidy?.canTidy ?? false
        canClear = workspace.tabs.contains(where: PinnedSection.closedByClear)
      }
    }
    private var info = Info()
    private var hasInfo = false
    func show(_ info: Info) {
      guard !hasInfo || info != self.info else { return }
      self.info = info
      hasInfo = true
      needsLayout = true
    }
    private let hairline = StillLayer()
    private let broom = StillLayer()
    /// `PinLineMark`'s pin, drawn only.
    private let pin = StillLayer()
    private let clear = Label(labelWithString: "Clear")
    /// Test only: the line was laid out starting with the pin.
    var startsWithPinForTesting: Bool { hasInfo && !pin.isHidden }

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      for l in [hairline, broom, pin] {
        l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "opacity": NSNull(),
                     "backgroundColor": NSNull()]
        layer?.addSublayer(l)
      }
      pin.isHidden = true
      DewType.track(clear, 12, weight: .medium)
      addSubview(clear)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
      super.layout()
      guard hasInfo else { return }
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let showsTidy = info.showsTidy
      let canTidy = info.canTidy
      let canClear = info.canClear
      let ink = NSColor.labelColor.opacity(0.65)
      // From the right: Clear (12 pt medium, 7 pt each side), 4 pt, the broom in a 26 pt box; the hairline before them.
      let right = bounds.width - (Metrics.tabContentInset - 10)
      clear.textColor = ink
      let cs = clear.intrinsicContentSize
      let clearBox = CGRect(x: right - (cs.width - 4) - 14, y: 0, width: (cs.width - 4) + 14, height: bounds.height)
      clear.frame = CGRect(x: clearBox.minX + 7 - 2, y: (bounds.height - cs.height) / 2, width: cs.width, height: cs.height)
      clear.alphaValue = canClear ? 1 : 0.45
      var left = clearBox.minX
      broom.isHidden = !showsTidy
      if showsTidy {
        let box = CGRect(x: clearBox.minX - 4 - 26, y: 0, width: 26, height: bounds.height)
        broom.frame = CGRect(x: box.midX - 7.5, y: box.midY - 7.5, width: 15, height: 15)
        // AppKit's raster of the SVG, tinted, the 45 % on the picture's own layer.
        if let image = DewImage.nsImage(named: DewSymbol.tidyBroom.rawValue),
           let tinted = WorkspaceRowTile.tint(image, ink, pointSize: 15, appearance: appearance, scale: scale) {
          broom.contents = tinted.image
          broom.contentsScale = scale
          broom.opacity = canTidy ? 1 : 0.45
        }
        left = box.minX
      }
      // `TidyWaveLine`'s resting hairline: primary at 14 %, 0.5 pt, 7 pt in from the row's start, 8 pt before the
      // buttons. Its edges on whole window pixels: at 1x the half point rounds to nothing and the
      // preview shows no line (unrounded it drew a faint line over two pixel rows), at 2x one pixel.
      var start = Metrics.tabContentInset - 7 + 7
      // With pinned pages above it, the pin first (`PinLineMark`: 11 pt medium, primary at 65 %, centered in a favicon's
      // box 7 pt in), the line 6 pt after it.
      pin.isHidden = !info.pagesAbove
      if info.pagesAbove,
         let image = SymbolImages.image("dew.pin.fill", pointSize: RowSize.symbol(11), weight: .medium, color: ink, appearance: appearance,
                                       scale: scale) {
        image.apply(to: pin)
        pin.bounds = CGRect(origin: .zero, size: image.size)
        pin.position = CGPoint(x: start + RowSize.favicon / 2, y: bounds.midY)
        start += RowSize.favicon + 6
      }
      hairline.backgroundColor = NSColor.labelColor.opacity(0.14).cgColor(in: appearance)
      let line = CGRect(x: start, y: (bounds.height - 0.5) / 2, width: max(0, left - 8 - start), height: 0.5)
      if let edges = Pixel.swiftUIEdges(line, in: self) {
        hairline.isHidden = false
        hairline.frame = edges
      } else {
        hairline.isHidden = true
      }
    }
  }
}
