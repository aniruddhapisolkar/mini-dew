import AppKit
import DewCore
import Quartz
import UniformTypeIdentifiers

/// The person's screenshots and recordings waiting to go with a report (the send sheet) or a reply (a report's thread):
/// added from an Open panel, a drop or a paste, each made ready off the main thread (`DewReportMediaPrep`: a cleaned
/// copy in a folder of the draft's own, removed with `close`), in the order they were added. Why one wasn't taken is
/// one line (`problem`) until the next is taken or removed.
@MainActor
final class ReportMediaDraft {
  private(set) var items: [DewReportMedia] = []
  /// What's still being made ready, by name, in the order it came (Send waits for them; a placeholder chip each).
  private(set) var pending: [(id: UUID, name: String)] = []
  /// How many are still being made ready.
  var preparing: Int { pending.count }
  private(set) var problem: String?
  private var folder: URL?
  var changed: (() -> Void)?
  /// While a send uploads them: nothing is added or taken off (a file's copy is what goes).
  var locked = false { didSet { if locked != oldValue { changed?() } } }

  var isEmpty: Bool { items.isEmpty && preparing == 0 }
  var bytes: Int { items.reduce(0) { $0 + $1.bytes } }

  /// The types the Open panel offers and a drop takes: pictures and movies.
  static let types: [UTType] = [.image, .movie]

  func remove(_ id: UUID) {
    guard !locked, let item = items.first(where: { $0.id == id }) else { return }
    items.removeAll { $0.id == id }
    try? FileManager.default.removeItem(at: item.file)
    problem = nil
    changed?()
  }

  /// Sent: the chips go (their copies with them).
  func clear() {
    for item in items { try? FileManager.default.removeItem(at: item.file) }
    items = []
    problem = nil
    changed?()
  }

  /// The sheet or thread closed: its copies go.
  func close() {
    if let folder { DewReportMediaPrep.removeFolder(folder) }
    folder = nil
    items = []
  }

  /// What it holds, handed over with its copies (to be sent again: `ReportRetry`); it holds nothing after, and closing
  /// it deletes nothing.
  func handOver() -> [DewReportMedia] {
    let handed = items
    folder = nil
    items = []
    return handed
  }

  /// Pictures and recordings made ready before, taken as its own (Try again): their copies go when it closes.
  func adopt(_ media: [DewReportMedia]) {
    guard !media.isEmpty, items.isEmpty, pending.isEmpty else { return }
    items = media
    folder = media[0].file.deletingLastPathComponent()
    changed?()
  }

  /// An Open panel for pictures and movies, over `window`.
  func choose(in window: NSWindow?) {
    guard !locked else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = Self.types
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.message = "Choose screenshots or screen recordings to send with it."
    panel.prompt = "Add"
    let done: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
      guard response == .OK, let urls = panel?.urls else { return }
      self?.add(urls.map { .file($0) })
    }
    if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
  }

  /// Whether a paste or drop holds something this takes: files, promised files, or picture data without words beside.
  static func accepts(_ pasteboard: NSPasteboard) -> Bool { DewAgentPicturePasteboard.hasPictures(pasteboard) }

  /// A paste's or drop's pictures, movies and files (a file that's neither is refused with why).
  func add(_ pasteboard: NSPasteboard) {
    guard !locked else { return }
    let room = max(1, DewReportMediaLimits.count - items.count)
    let found = DewAgentPicturePasteboard.sources(pasteboard, limit: room)
    add(found.sources, more: found.more)
  }

  func add(_ sources: [DewAgentPicturePasteboard.Source], more: Bool = false) {
    guard !locked, !sources.isEmpty else { return }
    guard items.count + preparing < DewReportMediaLimits.count else {
      problem = DewReportMediaRefusal.tooMany.message
      changed?()
      return
    }
    let folder = self.folder ?? DewReportMediaPrep.newFolder()
    self.folder = folder
    pending += sources.map { (UUID(), Self.name(of: $0)) }
    problem = nil
    changed?()
    Task { [weak self] in
      var refusal: DewReportMediaRefusal? = more ? .tooMany : nil
      for source in sources {
        let result = await Self.prepare(source, in: folder)
        guard let self else { return }
        if !self.pending.isEmpty { self.pending.removeFirst() }
        switch result {
        case .success(let media):
          if let why = DewReportMediaLimits.refusal(adding: media, to: self.items) {
            try? FileManager.default.removeItem(at: media.file)
            refusal = why
          } else {
            self.items.append(media)
          }
        case .failure(let why): refusal = why
        }
        self.problem = refusal?.message
        self.changed?()
      }
    }
  }

  /// What a source is called while it's made ready: a file by its name; a picture dropped or pasted by what it was.
  private static func name(of source: DewAgentPicturePasteboard.Source) -> String {
    switch source {
    case .file(let url), .document(let url): url.lastPathComponent
    case .promised: "Dropped picture"
    case .data: "Pasted picture"
    }
  }

  /// One source made ready: a file as it is; a promised one once written (then copied, before its folder goes); a
  /// pasteboard's picture data written to a file first ("Pasted picture.png").
  private static func prepare(_ source: DewAgentPicturePasteboard.Source, in folder: URL) async -> Result<DewReportMedia, DewReportMediaRefusal> {
    switch source {
    case .file(let url), .document(let url):
      return await Task.detached(priority: .userInitiated) { await DewReportMediaPrep.prepare(url, in: folder) }.value
    case .promised(let drop):
      guard let url = await DewAgentPicturePasteboard.firstURL(drop.stream, within: 20) else {
        drop.close()
        return .failure(.unreadable("The dropped file"))
      }
      let result = await Task.detached(priority: .userInitiated) { await DewReportMediaPrep.prepare(url, in: folder) }.value
      drop.close()
      return result
    case .data(let name, let changeCount, let index, let type):
      let written = await Task.detached(priority: .userInitiated) { () -> URL? in
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
        guard pasteboard.changeCount == changeCount, let items = pasteboard.pasteboardItems, items.indices.contains(index),
              let data = items[index].data(forType: NSPasteboard.PasteboardType(type)), data.count <= DewReportMediaLimits.picture else { return nil }
        let ext = UTType(type)?.preferredFilenameExtension ?? "png"
        let raw = folder.appendingPathComponent("pasted-\(UUID().uuidString)").appendingPathExtension(ext)
        guard (try? data.write(to: raw)) != nil else { return nil }
        return raw
      }.value
      guard let written else { return .failure(.unreadable("The pasted picture")) }
      // The pasted data is written under a name of Dew's own, then made ready as "Pasted picture".
      let named = folder.appendingPathComponent("Pasted picture-\(UUID().uuidString.prefix(8))").appendingPathExtension(written.pathExtension)
      try? FileManager.default.moveItem(at: written, to: named)
      let result = await Task.detached(priority: .userInitiated) { await DewReportMediaPrep.prepare(named, in: folder) }.value
      try? FileManager.default.removeItem(at: named)
      return result.map { media in
        DewReportMedia(id: media.id, kind: media.kind, name: "Pasted picture.\(media.file.pathExtension)", contentType: media.contentType,
                       file: media.file, bytes: media.bytes, sha256: media.sha256, duration: media.duration, thumbnail: media.thumbnail)
      }
    }
  }

  // MARK: Quick Look

  private var preview: Preview?

  /// Quick Look on the copy that goes: the view that owns the draft answers the panel's `acceptsPreviewPanelControl`
  /// (`previewControl`).
  func show(_ id: UUID) {
    guard let item = items.first(where: { $0.id == id }), let panel = QLPreviewPanel.shared() else { return }
    preview = Preview(url: item.file)
    if panel.isVisible { panel.dataSource = preview; panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
  }

  func beginPreview(_ panel: QLPreviewPanel) { panel.dataSource = preview }
  func endPreview(_ panel: QLPreviewPanel) { panel.dataSource = nil; preview = nil }
  var previewing: Bool { preview != nil }

  final class Preview: NSObject, QLPreviewPanelDataSource {
    let url: URL
    init(url: URL) { self.url = url }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { url as NSURL }
  }
}

/// What a report or reply carries of the person's own, under the text (the send sheet) or over the answer field (a
/// report's thread): with `addLink`, "Add a screenshot or recording" (the paperclip) first; then a chip each
/// (`DewAgentChip`'s file form, design rule K17: the picture or the recording's first frame, its name and "0:42 ·
/// 48 MB"), 10 pt apart, wrapping; a click on one shows it in Quick Look, its ✕ takes it off; one still being made
/// ready is a chip with a spinner and its name (design rule K26). Under them, while a send uploads them, a 3 pt bar of
/// how far it's got; the line saying why one wasn't taken (design rule K27); and while there are some, what goes:
/// "Location and camera details are taken out. What's on screen goes as it is."
@MainActor
final class ReportMediaStrip: NSView, DialogContent {
  private let app: AppState
  let draft: ReportMediaDraft
  private let add: LinkButton?
  private var chips: [(id: UUID, chip: DewAgentChip)] = []
  /// A chip for each one still being made ready, at a chip's size, a small spinner on its tile and its name
  /// (design rule K26).
  private var waiting: [(id: UUID, chip: DewAgentChip)] = []
  private let problem = reportLabel("", size: 13, color: .alertRed)
  /// How much of them has gone while a send uploads them (design rule K26's 3 pt bar under the chips); nil: no bar.
  var progress: Double? {
    didSet {
      guard progress != oldValue else { return }
      bar.fraction = progress ?? 0
      bar.isHidden = progress == nil
      if (progress == nil) != (oldValue == nil) { needsLayout = true; onResize?() }
    }
  }
  private lazy var bar: AccentProgressBar = {
    let bar = AccentProgressBar(fraction: 0, accent: app.palette.accent, thickness: 3)
    bar.isHidden = true
    bar.setAccessibilityLabel("Sending")
    addSubview(bar)
    return bar
  }()
  private let caption = reportLabel("Location and camera details are taken out. What's on screen goes as it is.", size: 12, color: Settings.secondaryText)
  /// Its height changed.
  var onResize: (() -> Void)?

  init(app: AppState, draft: ReportMediaDraft, addLink: Bool, id: String) {
    self.app = app
    self.draft = draft
    chipPrefix = id
    add = addLink ? LinkButton("Add a screenshot or recording", identifier: "\(id).add", symbol: "paperclip") { [weak draft] in
      draft?.choose(in: NSApp.keyWindow)
    } : nil
    super.init(frame: .zero)
    if let add {
      addSubview(add)
      ViewAnchors.tag(add, "\(id).add")
    }
    for label in [problem, caption] { addSubview(label) }
    AccessibilityFixes.setIdentifier("\(id).problem", on: problem)
    ViewAnchors.tag(self, id)
    show()
  }

  private let chipPrefix: String

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Shows the draft as it is now, keeping the chips of those still there.
  func show() {
    let ids = draft.items.map(\.id)
    if ids != chips.map(\.id) {
      var kept: [UUID: DewAgentChip] = [:]
      for (id, chip) in chips { if ids.contains(id) { kept[id] = chip } else { chip.removeFromSuperview() } }
      chips = draft.items.map { item in
        if let chip = kept[item.id] { return (item.id, chip) }
        let id = item.id
        let tile = DewAgentFileLook.Tile(thumbnail: item.thumbnail, symbol: item.kind == .picture ? "photo" : "video", pointSize: 16)
        let chip = DewAgentChip(app: app, tile: tile, name: item.name, detail: item.detail, spoken: item.spoken) { [weak self] in
          self?.draft.remove(id)
        }
        chip.action = { [weak self] in self?.draft.show(id) }
        addSubview(chip)
        return (id, chip)
      }
      // Ids by place: a chip that moved up when one before it went takes that place's id (and drops its own).
      for (index, (_, chip)) in chips.enumerated() {
        chip.setAccessibilityIdentifier("\(chipPrefix).chip.\(index)")
        ViewAnchors.tag(chip, "\(chipPrefix).chip.\(index)")
      }
    }
    for (_, chip) in chips { chip.removeLocked = draft.locked }
    let pending = draft.pending
    if pending.map(\.id) != waiting.map(\.id) {
      var kept: [UUID: DewAgentChip] = [:]
      for (id, chip) in waiting { if pending.contains(where: { $0.id == id }) { kept[id] = chip } else { chip.removeFromSuperview() } }
      waiting = pending.map { item in
        if let chip = kept[item.id] { return (item.id, chip) }
        let chip = DewAgentChip(app: app, tile: DewAgentFileLook.Tile(thumbnail: nil, symbol: "", pointSize: 16), name: item.name, detail: "",
                                spoken: "\(item.name), getting it ready") {}
        chip.removeLocked = true
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        let side: CGFloat = 16, middle = DewAgentChip.pictureInset + DewAgentChip.pictureSide / 2
        spinner.frame = CGRect(x: middle - side / 2, y: middle - side / 2, width: side, height: side)
        chip.addSubview(spinner)
        spinner.startAnimation(nil)
        addSubview(chip)
        return (item.id, chip)
      }
      for (index, (_, chip)) in waiting.enumerated() { ViewAnchors.tag(chip, "\(chipPrefix).waiting.\(index)") }
    }
    problem.stringValue = draft.problem ?? ""
    problem.isHidden = draft.problem == nil
    caption.isHidden = draft.items.isEmpty
    add?.isEnabled = !draft.locked && draft.items.count + draft.preparing < DewReportMediaLimits.count
    needsLayout = true
    onResize?()
  }

  var isEmpty: Bool { add == nil && chips.isEmpty && waiting.isEmpty && problem.isHidden }

  private static let gap = DewAgentChip.pictureGap
  private static let chipHeight = DewAgentChip.pictureSide + 2 * DewAgentChip.pictureInset

  private func chipFrames(width: CGFloat, top: CGFloat) -> [CGRect] {
    var x: CGFloat = 0, y = top
    return (chips + waiting).map { _, chip in
      let size = chip.size(maxWidth: width)
      if x > 0, x + size.width > width {
        x = 0
        y += Self.chipHeight + Self.gap
      }
      defer { x += size.width + Self.gap }
      return CGRect(x: x, y: y, width: size.width, height: Self.chipHeight)
    }
  }

  /// Each part's frame, top down, 8 pt apart (the chips `gap` apart, for their ✕).
  /// Where `plan` put the bar (none while it doesn't show).
  private var barFrame: CGRect?

  private func plan(width: CGFloat) -> (add: CGRect?, chips: [CGRect], labels: [(WrappingLabel, CGRect)], height: CGFloat) {
    var y: CGFloat = 0
    var addFrame: CGRect?
    if let add {
      let s = add.intrinsicContentSize
      addFrame = CGRect(x: -2, y: 0, width: s.width, height: s.height)
      y = s.height
    }
    var chipRects: [CGRect] = []
    if !chips.isEmpty || !waiting.isEmpty {
      // Room above for a ✕ hanging over a chip's corner.
      if y > 0 { y += Self.gap }
      chipRects = chipFrames(width: width, top: y)
      y = chipRects.last!.maxY
    }
    var labels: [(WrappingLabel, CGRect)] = []
    if progress != nil, !chipRects.isEmpty {
      y += 8
      barFrame = CGRect(x: 0, y: y, width: width, height: 3)
      y += 3
    } else {
      barFrame = nil
    }
    for label in [problem, caption] where !label.isHidden {
      if y > 0 { y += 6 }
      let h = label.height(for: width + 2, available: .greatestFiniteMagnitude)
      labels.append((label, CGRect(x: -1, y: y, width: width + 2, height: h)))
      y += h
    }
    return (addFrame, chipRects, labels, y)
  }

  func height(for width: CGFloat, available: CGFloat) -> CGFloat { plan(width: width).height }

  override func layout() {
    super.layout()
    let p = plan(width: bounds.width)
    if let add, let frame = p.add { add.frame = frame }
    for ((_, chip), frame) in zip(chips + waiting, p.chips) { chip.frame = frame }
    if let barFrame {
      bar.accent = app.palette.accent
      bar.frame = barFrame
    }
    for (label, frame) in p.labels { label.frame = frame }
  }

  /// A chip's ✕ hangs past the strip's edge: it's found first.
  override func hitTest(_ point: NSPoint) -> NSView? {
    if let superview {
      let window = superview.convert(point, to: nil)
      for (_, chip) in chips.reversed() { if let badge = chip.badgeHit(window) { return badge } }
    }
    return super.hitTest(point)
  }
}

/// A drop of pictures or movies anywhere on a sheet or thread (`ReportSheet`, `ReportThread`): while one is dragged over
/// it, the shared drop outline (`DropOutline`, lit, in the accent) round its card, 6 pt in at radius 12, and the drop goes
/// to `draft`.
@MainActor
final class ReportDropOutline {
  private let outline = DropOutline()
  /// The outline's own view, kept above the card (a layer added to the host's own draws under its subviews).
  private let overlay = Overlay()
  private weak var host: NSView?
  private let app: AppState
  private var look = DewAgentPicturePasteboard.DropLook()

  /// Draws only: clicks and drags go to what's under it.
  private final class Overlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  init(host: NSView, app: AppState) {
    self.host = host
    self.app = app
    outline.layer.isHidden = true
    overlay.wantsLayer = true
    overlay.layer?.addSublayer(outline.layer)
    // Pointer action: report-attach-drop
    host.registerForDraggedTypes(DewAgentPicturePasteboard.dragTypes)
  }

  /// Where the outline goes (the card's frame in `host`).
  func place(_ rect: CGRect) {
    guard let host else { return }
    // On top of whatever the host shows now (a thread builds its card again as it changes).
    if host.subviews.last !== overlay { host.addSubview(overlay, positioned: .above, relativeTo: nil) }
    overlay.frame = host.bounds
    outline.update(rect.insetBy(dx: 6, dy: 6), in: overlay.bounds, color: app.palette.accent, lit: true, cornerRadius: 12,
                   appearance: host.effectiveAppearance)
  }

  /// The draft it adds to: while it's locked, nothing is taken (and no outline shows).
  weak var draft: ReportMediaDraft?

  func entered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    let takes = draft?.locked != true && look.hasPictures(sender, entering: true)
    outline.layer.isHidden = !takes
    return takes ? .copy : []
  }

  func updated(_ sender: any NSDraggingInfo) -> NSDragOperation {
    let takes = draft?.locked != true && look.hasPictures(sender, entering: false)
    outline.layer.isHidden = !takes
    return takes ? .copy : []
  }

  func exited() { outline.layer.isHidden = true }

  /// Whether the outline shows (E2E: a capture of it without a drag).
  var shown: Bool {
    get { !outline.layer.isHidden }
    set { outline.layer.isHidden = !newValue }
  }

  func perform(_ sender: any NSDraggingInfo, into draft: ReportMediaDraft) -> Bool {
    outline.layer.isHidden = true
    guard !draft.locked, look.hasPictures(sender, entering: false) else { return false }
    draft.add(sender.draggingPasteboard)
    return true
  }
}
