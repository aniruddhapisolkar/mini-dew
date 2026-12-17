import AppKit
import DewCore
import Quartz

/// A dialog's wrapping label (`WrappingLabel`) at `size(base)`, following Text size (the report sheet's and thread's, and
/// their pictures' strip).
@MainActor
func reportLabel(_ text: String, size base: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> WrappingLabel {
  let label = WrappingLabel(text, font: DewType.font(base, weight: weight), color: color)
  DewType.track(label, base, weight: weight)
  return label
}

// Help's reports in AppKit: the send sheet for a problem or an idea, which shows everything that goes with it before
// it's sent, and Your reports, the list and each report's thread with the Dew team. No AI: it works with Settings › AI
// off.

/// Where the send sheet may be in its window (`ReportSheetRoom`, the same maths): the window's height, the top bar's, and
/// how far below the top bar the layer puts the sheet.
struct ReportSheetRoom: Equatable {
  var windowHeight: CGFloat
  var topBar: CGFloat
  var top: CGFloat
  static let margin: CGFloat = 24

  var maxHeight: CGFloat { max(300, windowHeight - topBar - 2 * Self.margin) }

  func lift(for height: CGFloat) -> CGFloat {
    let overflow = topBar + top + min(height, maxHeight) - (windowHeight - Self.margin)
    return max(0, min(top - Self.margin, overflow))
  }
}

// MARK: - The send sheet

/// `.report`: "Report a problem" / "Suggest an idea" (`ReportSheetView`), a wide dialog: the text, "Sent with it" (each
/// part a row, the diagnostics' ticks), what's too much, an error, and Send (⌘↩: ↩ is a new line) and Cancel (esc). At
/// most the window's height less 24 pt above and below (`ReportSheetRoom`), moved up to stay inside it; past that,
/// "Sent with it" scrolls.
@MainActor
final class ReportSheet: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private let request: ReportRequest
  private let dialog: WideDialog
  private let body = Body()
  private let bundle = ReportBundle()
  private let details = ReportDetails.current()
  private var crash: ReportCrashAttachment?
  private var includeCrash = false
  private var sending = false
  /// Send was pressed while Dew's log was still being read: it goes once the log is in (`ReportBundle.waitForLog`).
  private var waitingForLog = false
  private var error: String?
  private var observation: StateObservation?
  private var monitor: Any?
  /// The person's screenshots and recordings (`ReportMediaStrip`, under the text), and how much of them has gone while
  /// Send uploads them.
  private let media = ReportMediaDraft()
  private var mediaStrip: ReportMediaStrip!
  private var dropOutline: ReportDropOutline!
  private var uploaded: Double?
  /// The send while it uploads the pictures and recordings: Cancel then stops it, and no report is made.
  private var sendTask: Task<Void, Never>?
  /// Cancel (or esc) was pressed: a send under way stops while its pictures and recordings upload.
  private var stopping = false
  var room: ReportSheetRoom? { didSet { if room != oldValue { dialog.maxHeight = room?.maxHeight; needsLayout = true } } }

  // The parts.
  private let editor = Editor()
  private let sent = SentScroll()
  private let tooMuchLabel = reportLabel("", size: 12, color: .mildDanger)
  private let errorLabel = reportLabel("", size: 12, color: .mildDanger)
  private let signInNote = reportLabel("What you wrote stays here until you sign in.", size: 12, color: .secondaryLabelColor)
  private var send: PromptCard.ActionButton!
  private var signIn: PromptCard.ActionButton!
  private var cancel: PromptCard.ActionButton!

  private var isProblem: Bool { request.kind == .problem }
  private var backend: DewBackend? { env.backend }
  private var signedIn: Bool { backend?.account.isSignedIn == true }
  /// `signedIn` as `refresh` last read it (the body's layout reads this).
  fileprivate private(set) var shownSignedIn = false
  private var trimmed: String { editor.text.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var length: Int { DewReportLimits.length(trimmed) }
  private var selection: (bytes: Int, count: Int) { isProblem ? bundle.selection(crash: crash, includeCrash: includeCrash) : (0, 0) }
  private var tooMuch: Bool { selection.bytes > DewReportLimits.attachments || selection.count > DewReportLimits.attachmentCount }
  private var canSend: Bool {
    signedIn && !sending && !trimmed.isEmpty && length <= DewReportLimits.text && !bundle.capturingSlow && !tooMuch && media.preparing == 0
  }

  init(env: CommandEnvironment, app: AppState, request: ReportRequest) {
    self.env = env
    self.app = app
    self.request = request
    let problem = request.kind == .problem
    dialog = WideDialog(app: app, title: problem ? "Report a problem" : "Suggest an idea",
                            iconSpec: .symbol(problem ? "exclamationmark.bubble.fill" : "lightbulb.fill"),
                            text: problem ? "Say what happened and what you expected. The Dew team reads every report."
                                          : "Say what you'd like Dew to do, and why. The Dew team reads every idea.",
                            content: body, identifier: "report.sheet")
    super.init(frame: .zero)
    addSubview(dialog)
    ViewAnchors.tag(self, "report.sheet")
    body.sheet = self
    editor.placeholder = problem ? "Pages go blank after my Mac wakes from sleep…" : "A way to…"
    editor.changed = { [weak self] in self?.textChanged() }
    send = makeSend(title: "Send")
    signIn = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(title: "Sign in to send", role: .mainAction, testID: "report.signIn",
                                                                              shortcutEnabled: false) { [weak env] in
      if let backend = env?.backend { backend.askToSignIn(for: nil) } else { env?.modals.present(.signIn) }
    })
    cancel = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(title: "Cancel", role: .cancelAction, testID: "report.cancel") {
      [weak self, weak env] in
      self?.stopping = true
      env?.modals.dismiss()
    })
    AccessibilityFixes.setIdentifier("report.tooMuch", on: tooMuchLabel)
    AccessibilityFixes.setIdentifier("report.error", on: errorLabel)
    mediaStrip = ReportMediaStrip(app: app, draft: media, addLink: true, id: "report.media")
    media.changed = { [weak self] in
      self?.mediaStrip.show()
      self?.refresh(rows: false)
    }
    // A paste of pictures or files in the text adds them (words paste as words).
    editor.pastePictures = { [weak self] pasteboard in
      guard let self, ReportMediaDraft.accepts(pasteboard) else { return false }
      self.media.add(pasteboard)
      return true
    }
    for view in [editor, mediaStrip!, sent, tooMuchLabel, errorLabel, signInNote, send!, signIn!, cancel!] as [NSView] { body.addSubview(view) }
    dropOutline = ReportDropOutline(host: self, app: app)
    dropOutline.draft = media
    editor.dropTarget = self
    sent.sheet = self
    load()
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.backend?.account.isSignedIn
      _ = self.bundle.samples.count
      _ = self.bundle.events.count
      _ = self.bundle.log
      _ = self.bundle.dumps.count
      _ = self.bundle.payloads.count
      _ = self.bundle.slow.count
      _ = self.bundle.capturingSlow
      _ = self.bundle.slowFailed
      _ = self.bundle.includeHealth
      _ = self.bundle.includeProblems
      _ = self.bundle.includeSettings
      _ = self.bundle.settingsFile
      _ = self.bundle.includeLog
      _ = self.bundle.includeDumps
      _ = self.bundle.includePayloads
      _ = self.bundle.includeSlow
      _ = self.bundle.pageErrors
      _ = self.bundle.includePageErrors
      _ = self.bundle.payloadFiles.count
      _ = self.bundle.crashFile
    }, changed: { [weak self] _ in self?.refresh() })
    // What a failed send kept for Try again (or, opened another way meanwhile, still kept): its pictures and recordings.
    media.adopt(ReportRetry.take(request.kind.rawValue, store: backend?.reports).media)
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize { dialog.fittingSize }

  /// Where the layer puts it: its height in the room it has, moved up (`lift`) to keep 24 pt below it.
  func frame(in bounds: CGRect, topBarHeight: CGFloat, top: CGFloat) -> CGRect {
    room = ReportSheetRoom(windowHeight: bounds.height, topBar: topBarHeight, top: top)
    let size = dialog.fittingSize
    let lift = room?.lift(for: size.height) ?? 0
    return CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: topBarHeight + top - lift, width: size.width, height: size.height)
  }

  override func layout() {
    super.layout()
    dialog.frame = bounds
    dropOutline.place(bounds)
  }

  // MARK: A drop of pictures or movies anywhere on the sheet

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { dropOutline.entered(sender) }
  override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { dropOutline.updated(sender) }
  override func draggingExited(_ sender: (any NSDraggingInfo)?) { dropOutline.exited() }
  // Pointer action: report-attach-drop
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { dropOutline.perform(sender, into: media) }
  /// The drop outline, as a drag over the sheet shows it (E2E captures).
  var dropOutlineShown: Bool {
    get { dropOutline.shown }
    set { dropOutline.shown = newValue }
  }

  // Quick Look on a chip's picture or recording (`ReportMediaDraft.show`).
  override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { media.previewing }
  override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { media.beginPreview(panel) }
  override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { media.endPreview(panel) }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    guard let window else {
      Self.removePreview()
      // Canceled while the pictures and recordings upload: the send stops there, and no report is made. (Once they're
      // up, the report goes, as one without them does.) Taken away by another modal, it goes on and says how it went;
      // its copies go once it's done.
      if stopping, (uploaded ?? 1) < 1 { sendTask?.cancel() }
      if !sending { media.close() }
      return
    }
    // The text field has the keys: ⌘↩ sends, esc cancels.
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.window === self.window else { return event }
      if event.matches(keyCapTokens: ["command", "return"]) {
        if self.signedIn { self.sendReport() }
        return nil
      }
      if event.matches(keyCapTokens: ["esc"]) {
        self.stopping = true
        self.env.modals.dismiss()
        return nil
      }
      return event
    }
    DispatchQueue.main.async { [weak self] in self?.editor.focus() }
    _ = window
  }

  private func textChanged() {
    backend?.reports.drafts[request.kind] = editor.text
    // A keystroke changes only the count and Send, never the rows (a ticked box keeps its focus).
    refresh(rows: false)
  }

  private func load() {
    editor.text = backend?.reports.drafts[request.kind] ?? ""
    guard isProblem else { return }
    let source = env.diagnostics
    let slow = request.slow
    let bundle = self.bundle
    Task { await bundle.load(source, slow: slow) }
    // The page in front's errors: read now, offered unticked (`ReportPageErrorsReading`).
    let app = self.app
    Task { bundle.pageErrors = await ReportPageErrorsReading.read(app: app) }
    let path = request.crashReportPath
    let fromNote = request.fromCrashNote
    let appName = Bundle.main.executableURL?.lastPathComponent ?? "Dew"
    let bundleID = Bundle.main.bundleIdentifier ?? LaunchOptions.productionBundleIdentifier
    let directories = Self.crashDirectories
    Task { [weak self] in
      let found = await Task.detached(priority: .userInitiated) {
        ReportCrashAttachment.find(path: path, in: directories, appName: appName, appBundleID: bundleID)
      }.value
      guard let self else { return }
      self.crash = found
      self.bundle.setCrash(found)
      // Ticked only for the note's own report: a page crash has none, and Dew's latest crash may be another one.
      let own = path.flatMap { CrashReports.reportFile(at: $0)?.resolvingSymlinksInPath() }
      self.includeCrash = fromNote && own != nil && found?.url.resolvingSymlinksInPath() == own && found?.tooLarge == false
      self.refresh()
    }
  }

  private func makeSend(title: String) -> PromptCard.ActionButton {
    let button = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(title: title, role: .mainAction, keys: ["command", "return"], testID: "report.send") {
      [weak self] in self?.sendReport()
    })
    // Whether Send waits for the log, for the suites (`.e2eFrame(waitingForLog ? … : …)`).
    ViewAnchors.tag(button, waitingForLog ? "report.sendWaitsForLog" : "report.sendReady")
    return button
  }

  /// What the rows show, but not what's ticked: they're built again only when this changes.
  private var rowsKey: String {
    let b = bundle
    return [b.samples.count, b.events.count, b.dumps.count, b.payloads.count, b.slow.count, b.log?.utf8.count ?? -1].map(String.init).joined(separator: ",")
      + "\(b.capturingSlow)\(b.slowFailed)\(crash?.name ?? "")\(crash?.tooLarge == true)\(b.problems.prefix(3))\(b.pageErrors?.count ?? -1)"
  }
  private var shownRowsKey: String?
  /// The log's row while it's read: "Reading…" after its tick only while it's ticked, set in place so the box keeps its focus.
  private weak var readingCheck: Check?

  /// Everything shown again (what's ticked, the bundle, the sign-in); the rows only when what they show changed.
  private func refresh(rows: Bool = true) {
    if rows, rowsKey != shownRowsKey {
      shownRowsKey = rowsKey
      sent.rebuild()
    }
    if let row = readingCheck, bundle.log == nil, bundle.includeLog != (row.trailing != nil) {
      row.trailing = bundle.includeLog ? Reading() : nil
      row.needsLayout = true
    }
    sent.header?.seeAll.isEnabled = selection.count > 0
    tooMuchLabel.stringValue = "That's more than a report can carry (\(ReportBundle.size(DewReportLimits.attachments))). Untick something."
    tooMuchLabel.isHidden = !tooMuch
    errorLabel.stringValue = error ?? ""
    errorLabel.isHidden = error == nil
    // "Reading Dew's log…" while Send waits for it, "Sending…" while it goes (the button's title, the same all the way, so
    // nothing beside it moves). How much of the pictures and recordings has gone is the strip's bar (design rule K26).
    let title = waitingForLog ? "Reading Dew's log…" : sending ? "Sending…" : "Send"
    mediaStrip?.progress = sending ? uploaded.flatMap { $0 < 1 ? $0 : nil } : nil
    if send.accessibilityLabel() != title {
      let old = send!
      send = makeSend(title: title)
      // In the old one's place at once, so its pointer follows its state under a still pointer (`Pointer.refresh`).
      send.frame = old.frame
      body.replaceSubview(old, with: send)
    }
    shownSignedIn = signedIn
    signInNote.isHidden = signedIn
    send.isHidden = !signedIn
    signIn.isHidden = signedIn
    send.alphaValue = canSend ? 1 : 0.5
    send.isEnabled = canSend
    editor.limitNote(length: length)
    body.needsLayout = true
    dialog.needsLayout = true
    superview?.needsLayout = true
  }

  // MARK: Rows

  fileprivate func sentRows() -> [NSView] {
    var rows: [NSView] = []
    let header = SentHeader(showsAll: isProblem) { [weak self] in
      guard let self else { return }
      Self.showEverything(self.bundle.attachments(crash: self.crash, includeCrash: self.includeCrash))
    }
    header.seeAll.isEnabled = selection.count > 0
    rows.append(header)
    rows.append(SentRow(icon: "app.badge", title: "Dew \(details.app.version)"))
    rows.append(SentRow(icon: "laptopcomputer", title: details.macLine))
    if isProblem { rows += diagnosticRows() }
    if isProblem, let crash {
      let when = crash.time.formatted(date: .abbreviated, time: .shortened)
      let size = ByteCountFormatter.string(fromByteCount: Int64(crash.bytes), countStyle: .file)
      let row = Check(title: "Dew's crash report from \(when) (\(size))", isOn: includeCrash, id: "report.includeCrash", lines: 1) { [weak self] on in
        self?.includeCrash = on
        self?.refresh()
      }
      row.box.isEnabled = !crash.tooLarge
      row.trailing = LinkButton("Show", identifier: "report.showCrash") { Self.showRedacted(crash) }
      rows.append(row)
      rows.append(Caption(crash.tooLarge ? "It's too large to send." : "Your name and folders are taken out before it's sent."))
    }
    return rows
  }

  /// The flight recorder's rows: health, recent problems, the log, "Dew is slow right now", crash dumps, macOS's reports.
  private func diagnosticRows() -> [NSView] {
    var rows: [NSView] = []
    let b = bundle
    if request.slow || !b.slow.isEmpty {
      if b.capturingSlow {
        rows.append(Working("Watching Dew for 10 seconds…", id: "report.slowCapturing"))
      } else if b.slowFailed {
        let row = SentRow(icon: "exclamationmark.triangle", title: "macOS didn't let Dew sample itself. Dew's health below still has the last seconds.",
                          secondary: true, wraps: true)
        row.setAccessibilityIdentifier("report.slowFailed")
        rows.append(row)
      } else if !b.slow.isEmpty {
        rows.append(check(\.includeSlow, "Dew was slow: what Dew and its GPU process were doing for 3 seconds", size: b.slow.reduce(0) { $0 + $1.bytes },
                          id: "report.includeSlow"))
      }
    }
    // Its label says what it holds (`bundle.healthLabel`: the freezes too, or only those); the chart only with samples.
    if let label = b.healthLabel {
      rows.append(check(\.includeHealth, label, id: "report.includeHealth"))
      if !b.samples.isEmpty { rows.append(ReportHealthChart(samples: b.samples, app: app)) }
    }
    if b.settingsFile != nil { rows.append(check(\.includeSettings, ReportBundle.settingsLabel, id: "report.includeSettings")) }
    if !b.events.isEmpty {
      let problems = b.problems
      rows.append(check(\.includeProblems, problems.isEmpty ? "What Dew noted, last 2 hours, with each page's site: no problems"
                                                            : "Recent problems, with each page's site: \(problems.prefix(3).joined(separator: ", "))",
                        id: "report.includeProblems"))
    }
    if let log = b.log {
      if !log.isEmpty { rows.append(check(\.includeLog, "Dew's log (addresses and your name taken out)", size: log.utf8.count, id: "report.includeLog")) }
    } else {
      // Still being read: its tick is there already, so it can be left out without waiting (Send's wait ends too).
      let row = check(\.includeLog, "Dew's log (addresses and your name taken out)", id: "report.includeLogReading")
      if b.includeLog { row.trailing = Reading() }
      readingCheck = row
      rows.append(row)
    }
    if !b.dumps.isEmpty {
      rows.append(check(\.includeDumps, "Crash dumps from the last day (\(b.dumps.count))", size: b.dumpBytes, id: "report.includeDumps"))
      rows.append(Caption("Dew's and its helpers'. They can hold parts of the pages that were open, private ones too, and their addresses, and folder and user names in file paths."))
    }
    if !b.payloads.isEmpty {
      rows.append(check(\.includePayloads, "macOS's reports on Dew from the last week (\(b.payloads.count))", size: b.payloadBytes, id: "report.includePayloads"))
    }
    if let found = b.pageErrors {
      // Last: it comes in after the sheet opens, so nothing moves under a click. Unticked every time; Show writes
      // exactly the file that would go.
      let row = check(\.includePageErrors, ReportPageErrors.label(count: found.count, site: found.site), id: "report.includePageErrors")
      row.trailing = LinkButton("Show", identifier: "report.showPageErrors") { Self.show(found.file) }
      rows.append(row)
      rows.append(Caption("What the page's own code reported, to tell a Dew bug from a site's. Emails, numbers and tokens are taken out."))
    }
    return rows
  }

  private func check(_ key: ReferenceWritableKeyPath<ReportBundle, Bool>, _ title: String, size: Int? = nil, id: String) -> Check {
    Check(title: size.map { "\(title) · \(ReportBundle.size($0))" } ?? title, isOn: bundle[keyPath: key], id: id, lines: 2) { [weak self] on in
      self?.bundle[keyPath: key] = on
    }
  }

  // MARK: Send

  /// Send always carries the log when it's ticked: still being read, the button says "Reading Dew's log…" and the
  /// report goes once it's in, or after `ReportBundle.logWait` with a line saying it wasn't ready.
  private func sendReport() {
    guard canSend, let backend else { return }
    let bundle = self.bundle
    let waits = isProblem && bundle.includeLog && bundle.log == nil
    sending = true
    waitingForLog = waits
    error = nil
    refresh(rows: false)
    let env = self.env
    let fromNote = request.fromCrashNote
    let modalID = env.modals.modalID
    let media = self.media.items
    uploaded = media.isEmpty ? nil : 0
    self.media.locked = true
    // Held until it's done: a send goes on when another modal takes the sheet away.
    sendTask = Task { [self] in
      defer {
        sending = false
        uploaded = nil
        self.media.locked = false
        if window == nil { self.media.close() } else { refresh(rows: false) }
      }
      if waits {
        await bundle.waitForLog()
        waitingForLog = false
        // Canceled while waiting: nothing goes.
        guard !stopping else { return }
        refresh(rows: false)
      }
      let submission = DewReportSubmission(kind: self.request.kind, text: self.trimmed, app: self.details.app, mac: self.details.mac,
                                           attachments: self.isProblem ? bundle.attachments(crash: self.crash, includeCrash: self.includeCrash) : [])
      do {
        let report = try await backend.reports.send(submission, media: media) { [weak self] part in
          // Whole percents only: the button's title changes with them.
          guard let self, let shown = self.uploaded, (part * 100).rounded(.down) != (shown * 100).rounded(.down) else { return }
          self.uploaded = part
          self.refresh(rows: false)
        }
        self.media.clear()
        if fromNote { (env.context as? AppState)?.crashNoteReported() }
        // Sent: the sheet closes, unless the person has gone on to another modal meanwhile.
        if env.modals.modalID == modalID { env.modals.dismiss() }
        backend.toast?("\(report.kind == .idea ? "Idea" : "Report") sent: \(report.code)", "Follow it in Help › Your reports.", "checkmark.circle.fill", false)
      } catch is CancellationError {
        // Canceled.
      } catch {
        // Canceled while an upload URL was asked for: that comes back as a transport error, not a CancellationError.
        if stopping || Task.isCancelled { return }
        let message = DewAPIError.from(error).errorDescription
        // The sheet went meanwhile: what went wrong shows where the person is.
        if window == nil {
          // Try again opens it again, its words (`drafts`) and its pictures and recordings with it.
          let request = self.request
          ReportRetry.offer(env: env, title: "\(request.kind == .idea ? "Idea" : "Report") not sent", message: ReportRetry.words(error), key: request.kind.rawValue,
                            media: self.media.handOver()) { env.modals.present(.report(request)) }
        } else {
          self.error = message
        }
      }
    }
  }

  /// Where Show writes the redacted copy; removed when the sheet closes.
  static var previewFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Dew report preview", isDirectory: true) }

  static func removePreview() { try? FileManager.default.removeItem(at: previewFolder) }

  static func showRedacted(_ crash: ReportCrashAttachment) {
    let folder = previewFolder
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent(crash.name)
    guard (try? crash.redacted.write(to: file, atomically: true, encoding: .utf8)) != nil else { return }
    CrashNoteFinder.show(file, true)
  }

  /// One file as it would be sent, selected in Finder.
  static func show(_ attachment: DewReportAttachment) {
    let folder = previewFolder
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent(attachment.name)
    guard let text = attachment.text, (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return }
    CrashNoteFinder.show(file, true)
  }

  static func showEverything(_ attachments: [DewReportAttachment]) {
    let folder = previewFolder
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for attachment in attachments {
      let file = folder.appendingPathComponent(attachment.name)
      if let text = attachment.text { try? text.write(to: file, atomically: true, encoding: .utf8) }
      if let base64 = attachment.base64, let data = Data(base64Encoded: base64) { try? data.write(to: file) }
    }
    CrashNoteFinder.show(folder, false)
  }

  /// Where Dew's crash reports are looked for (E2E points it at a made-up folder).
  static var crashDirectories: [URL] = CrashReports.directories

  // MARK: Layout of the content (16 pt apart)

  /// A view that draws nothing and takes no clicks: an E2E frame's probe.
  final class PassThrough: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// The dialog's content: the text (80…130 pt), "Sent with it" (gives way first: as tall as its rows, at least about four
  /// of them once it scrolls), what's too much, an error, the sign-in note, the buttons.
  final class Body: NSView, DialogContent {
    weak var sheet: ReportSheet?
    override var isFlipped: Bool { true }

    private func parts(_ s: ReportSheet) -> [NSView] {
      [s.tooMuchLabel, s.errorLabel, s.signInNote].filter { !$0.isHidden }
    }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      guard let s = sheet else { return 0 }
      return plan(s, width: width, available: available).total
    }

    private func plan(_ s: ReportSheet, width: CGFloat, available: CGFloat) -> (editor: CGFloat, sent: CGFloat, total: CGFloat) {
      let fixed = parts(s).reduce(CGFloat(0)) { $0 + ($1 as! WrappingLabel).height(for: width, available: .greatestFiniteMagnitude) + 16 }
        + PromptCard.ActionButton.height + s.mediaStrip.height(for: width, available: .greatestFiniteMagnitude) + 16
      let rows = s.sent.rowsHeight(width: width)
      let sentMin = min(rows, SentScroll.least)
      let editor = min(130, max(80, available - fixed - 16 - sentMin - 16))
      let sent = min(rows, max(sentMin, available - fixed - 16 - editor - 16))
      return (editor, sent, editor + 16 + sent + 16 + fixed)
    }

    override func layout() {
      super.layout()
      guard let s = sheet else { return }
      let width = bounds.width
      let p = plan(s, width: width, available: bounds.height)
      var y: CGFloat = 0
      s.editor.frame = CGRect(x: 0, y: y, width: width, height: p.editor)
      y += p.editor + 16
      let mh = s.mediaStrip.height(for: width, available: .greatestFiniteMagnitude)
      s.mediaStrip.frame = CGRect(x: 0, y: y, width: width, height: mh)
      y += mh + 16
      s.sent.frame = CGRect(x: 0, y: y, width: width, height: p.sent)
      y += p.sent + 16
      for label in parts(s) {
        let h = (label as! WrappingLabel).height(for: width, available: .greatestFiniteMagnitude)
        // 1 pt out: the wrapping field's own inset put its words 1 pt right of "Sent with it" and the editor (measured
        // on a test Mac), not on the column.
        label.frame = CGRect(x: -1, y: y, width: width, height: h)
        y += h + 16
      }
      // Send and Cancel in the modals' row (`ModalButtonRow`), 2 pt out; side by side from the left if it doesn't fit.
      let main: PromptCard.ActionButton = s.shownSignedIn ? s.send : s.signIn
      let mw = main.naturalWidth
      if let frames = ModalButtonRow.frames(widths: [mw, s.cancel.naturalWidth], roles: [main.role, s.cancel.role],
                                                              x: -2, inner: width + 4, y: y, height: PromptCard.ActionButton.height) {
        main.frame = frames[0]
        s.cancel.frame = frames[1]
        return
      }
      main.frame = CGRect(x: -2, y: y, width: mw, height: PromptCard.ActionButton.height)
      s.cancel.frame = CGRect(x: -2 + mw + 8, y: y, width: s.cancel.naturalWidth, height: PromptCard.ActionButton.height)
    }
  }

  /// The text (`TextEditor`): body, 6 × 8 pt in, on primary at 5 % (r10), the placeholder in tertiary; the count once it's
  /// within 500 of the limit (red past it).
  final class Editor: NSView, NSTextViewDelegate {
    private let scroll = NSScrollView()
    private let textView = PictureTakingTextView()
    /// A paste with pictures or files: true when the sheet took it (else it pastes as text).
    var pastePictures: ((NSPasteboard) -> Bool)? {
      get { textView.pastePictures }
      set { textView.pastePictures = newValue }
    }
    var dropTarget: NSView? {
      get { textView.dropTarget }
      set { textView.dropTarget = newValue }
    }
    private let placeholderLabel = Label(labelWithString: "")
    private let count = Label(labelWithString: "")
    /// `TextEditor`'s frame (`e2eFrame("report.text")`): the box less its 6 × 8 pt padding, whatever the text's length.
    private let textFrame = PassThrough()
    var changed: (() -> Void)?
    var placeholder: String = "" { didSet { placeholderLabel.stringValue = placeholder } }
    var text: String {
      get { textView.string }
      set { textView.string = newValue; placeholderLabel.isHidden = !newValue.isEmpty }
    }

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.cornerRadius = 10
      layer?.cornerCurve = .continuous
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      textView.drawsBackground = false
      DewType.track(textView, 13)
      textView.isRichText = false
      textView.allowsUndo = true
      textView.textContainerInset = NSSize(width: 6, height: 8)
      textView.isVerticallyResizable = true
      textView.autoresizingMask = [.width]
      textView.textContainer?.widthTracksTextView = true
      textView.delegate = self
      textView.setAccessibilityIdentifier("report.text")
      scroll.documentView = textView
      addSubview(scroll)
      addSubview(textFrame)
      ViewAnchors.tag(textFrame, "report.text")
      DewType.track(placeholderLabel, 13)
      placeholderLabel.textColor = .tertiaryLabelColor
      addSubview(placeholderLabel)
      DewType.track(count, 10)
      count.isHidden = true
      addSubview(count)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func focus() { window?.makeFirstResponder(textView) }

    func textDidChange(_ notification: Notification) {
      placeholderLabel.isHidden = !textView.string.isEmpty
      changed?()
    }

    func limitNote(length: Int) {
      count.isHidden = length <= DewReportLimits.text - 500
      count.stringValue = "\(length) / \(DewReportLimits.text)"
      count.textColor = length > DewReportLimits.text ? .mildDanger : .secondaryLabelColor
      needsLayout = true
    }

    override func layout() {
      super.layout()
      layer?.backgroundColor = NSColor.labelColor.opacity(0.05).cgColor(in: effectiveAppearance)
      scroll.frame = bounds
      textFrame.frame = bounds.insetBy(dx: 6, dy: 8)
      textView.frame.size.width = scroll.contentSize.width
      // At least as tall as the box: a click anywhere in it, under a short text too, puts the caret in the text.
      textView.minSize = NSSize(width: 0, height: scroll.contentSize.height)
      if textView.frame.height < scroll.contentSize.height { textView.frame.size.height = scroll.contentSize.height }
      let ps = placeholderLabel.intrinsicContentSize
      placeholderLabel.frame = CGRect(x: 11 - 2 + 5, y: 8, width: min(ps.width, bounds.width - 20), height: ps.height)
      let cs = count.intrinsicContentSize
      count.frame = CGRect(x: bounds.width - 8 - cs.width + 2, y: bounds.height - 8 - cs.height, width: cs.width, height: cs.height)
    }
  }

  /// The report's text: a paste of pictures or files goes to the sheet (`pastePictures`), and a drag of them isn't taken
  /// here (as a file's path would be) but handed to the sheet under it (`dropTarget`, `ReportDropOutline`).
  final class PictureTakingTextView: NSTextView {
    var pastePictures: ((NSPasteboard) -> Bool)?
    weak var dropTarget: NSView?
    private var forwarding = false

    override func paste(_ sender: Any?) {
      if pastePictures?(.general) == true { return }
      super.paste(sender)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      dropUndoSteps(leaving: newWindow)
      super.viewWillMove(toWindow: newWindow)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
      forwarding = dropTarget != nil && ReportMediaDraft.accepts(sender.draggingPasteboard)
      return forwarding ? dropTarget!.draggingEntered(sender) : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
      forwarding ? dropTarget!.draggingUpdated(sender) : super.draggingUpdated(sender)
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
      if forwarding { dropTarget?.draggingExited(sender) } else { super.draggingExited(sender) }
    }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { forwarding ? true : super.prepareForDragOperation(sender) }
    // Pointer action: report-attach-drop
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
      forwarding ? dropTarget!.performDragOperation(sender) : super.performDragOperation(sender)
    }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { if !forwarding { super.concludeDragOperation(sender) } }
  }

  /// "Sent with it" (`ReportSentScroll`): as tall as its rows while the sheet fits its window; past that, the room that's
  /// left, scrolling, with a soft edge where more is above or below, and a thumb in the margin while it scrolls.
  final class SentScroll: NSView {
    weak var sheet: ReportSheet?
    static let fade: CGFloat = 36
    static let least: CGFloat = 120
    private let scroll = NSScrollView()
    private let stack = CappedScroll.Stack()
    private let mask = StillGradientLayer()
    private let thumb = StillLayer()
    /// The E2E tests' probes (nothing drawn): the rows' own frame (`report.sent`, as tall as the rows), where it fades above
    /// and below, and the thumb.
    private let rowsFrame = PassThrough()
    private let fadeAbove = PassThrough()
    private let fadeBelow = PassThrough()
    private let thumbFrame = PassThrough()

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      stack.spacing = 8
      scroll.drawsBackground = false
      scroll.documentView = stack
      scroll.contentView.postsBoundsChangedNotifications = true
      updateScrollers()
      addSubview(scroll)
      thumb.cornerRadius = 2
      thumb.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
      layer?.addSublayer(thumb)
      // "Sent with it" and its rows: one group for VoiceOver (`.accessibilityElement(children: .contain)`).
      stack.setAccessibilityElement(true)
      stack.setAccessibilityRole(.group)
      stack.setAccessibilityIdentifier("report.sent")
      stack.addSubview(rowsFrame)
      ViewAnchors.tag(rowsFrame, "report.sent")
      ViewAnchors.tag(fadeAbove, "report.sentScroll.fadeAbove")
      ViewAnchors.tag(fadeBelow, "report.sentScroll.fadeBelow")
      ViewAnchors.tag(thumbFrame, "report.sentScroll.indicator")
      ViewAnchors.tag(self, "report.sentScroll")
      NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
      NotificationCenter.default.addObserver(self, selector: #selector(stylesChanged), name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var clipsToBounds: Bool { get { false } set {} }

    /// E2E: always-shown scrollers without a mouse (the system's setting is the whole Mac's); read when a sheet opens.
    static var forcedLegacy: Bool?
    private var legacy: Bool { Self.forcedLegacy ?? (NSScroller.preferredScrollerStyle == .legacy) }

    /// The rows' width in `width`: an always-shown scroller takes its own width at the right, so the rows end before it
    /// (laid out at the whole width, their right ends went under it: "See everyth").
    private func rowsWidth(_ width: CGFloat) -> CGFloat {
      guard legacy else { return width }
      return max(0, width - NSScroller.scrollerWidth(for: scroll.verticalScroller?.controlSize ?? .regular, scrollerStyle: .legacy))
    }

    private func updateScrollers() {
      // Always-shown scrollers (a mouse) stay, so they can be dragged; overlay ones are replaced by the thumb.
      scroll.scrollerStyle = legacy ? .legacy : .overlay
      scroll.hasVerticalScroller = legacy
    }

    @objc private func stylesChanged() { updateScrollers(); needsLayout = true }
    @objc private func scrolled() { updateEdges() }

    /// "Sent with it" and See everything, the first row.
    var header: SentHeader? { stack.rows.first as? SentHeader }

    func rebuild() {
      guard let sheet else { return }
      stack.rows = sheet.sentRows()
      needsLayout = true
    }

    func rowsHeight(width: CGFloat) -> CGFloat { stack.height(for: rowsWidth(width)) }

    override func layout() {
      super.layout()
      scroll.frame = bounds
      let width = rowsWidth(bounds.width)
      let h = stack.height(for: width)
      stack.frame = CGRect(x: 0, y: 0, width: width, height: max(h, bounds.height))
      rowsFrame.frame = CGRect(x: 0, y: 0, width: width, height: h)
      updateEdges()
    }

    private func updateEdges() {
      let clip = scroll.contentView.bounds
      let rows = stack.height(for: rowsWidth(bounds.width))
      let above = clip.minY > 1
      let below = rows > clip.maxY + 1
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if above || below {
        let h = max(1, bounds.height)
        let f = Double(Self.fade / h)
        mask.frame = bounds
        mask.startPoint = CGPoint(x: 0.5, y: 0)
        mask.endPoint = CGPoint(x: 0.5, y: 1)
        let faint = NSColor.black.withAlphaComponent(0.08).cgColor, solid = NSColor.black.cgColor
        mask.colors = [above ? faint : solid, solid, solid, below ? faint : solid]
        mask.locations = [0, NSNumber(value: above ? f : 0), NSNumber(value: below ? 1 - f : 1), 1]
        scroll.layer?.mask = mask
      } else {
        scroll.layer?.mask = nil
      }
      // Where it fades (`if moreAbove { … e2eFrame("report.sentScroll.fadeAbove") }`): there only while it does.
      place(fadeAbove, above, CGRect(x: 0, y: 0, width: bounds.width, height: Self.fade))
      place(fadeBelow, below, CGRect(x: 0, y: bounds.height - Self.fade, width: bounds.width, height: Self.fade))
      // The thumb in the sheet's margin, right of the rows (4 pt, primary at 30 %).
      let shows = !legacy && (above || below) && rows > bounds.height && bounds.height > 0
      thumb.isHidden = !shows
      if shows {
        let viewport = bounds.height
        let t = max(24, viewport * viewport / rows)
        let progress = min(1, max(0, clip.minY / (rows - viewport)))
        thumb.backgroundColor = NSColor.labelColor.opacity(0.3).cgColor(in: effectiveAppearance)
        thumb.frame = CGRect(x: bounds.width + 16 - 2, y: progress * (viewport - t), width: 4, height: t)
      }
      place(thumbFrame, shows, thumb.frame)
      CATransaction.commit()
    }

    /// A probe in its place while `on`, out of the view (not found) while not.
    private func place(_ probe: NSView, _ on: Bool, _ frame: CGRect) {
      if on {
        if probe.superview !== self { addSubview(probe) }
        probe.frame = frame
      } else if probe.superview != nil {
        probe.removeFromSuperview()
      }
    }

    // MARK: A focused row scrolls into view: the least scroll that shows it, over 0.2 s at the app's length on the ease
    // out, stepped by a display link.

    private static var revealDuration: CFTimeInterval { Motion.duration(0.2) }
    private var focusObservation: NSKeyValueObservation?
    private var revealLink: CADisplayLink?
    private var reveal: (from: CGFloat, to: CGFloat, start: CFTimeInterval)?
    /// Where the last step put the list: anything else moving it (a wheel, a trackpad, the scroller) ends the reveal.
    private var revealAt: CGFloat = 0

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      focusObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
        MainActor.assumeIsolated { self?.revealFocused(window.firstResponder as? NSView) }
      }
      if window == nil { stopReveal() }
    }

    private func revealFocused(_ focused: NSView?) {
      // Only a checkbox scrolls its row into view (See everything and the crash row's Show, a button in the same row,
      // don't).
      guard let box = focused as? NSButton, let check = box.superview as? Check, check.box === box, check.isDescendant(of: stack) else { return }
      // Against laid-out rows (a row added in this pass has no frame yet) in the list's laid-out height (the sheet sets
      // it).
      if let sheet { sheet.layoutSubtreeIfNeeded() } else { layoutSubtreeIfNeeded() }
      let clip = scroll.contentView
      let row = stack.convert(box.bounds, from: box)
      // Where the list is headed: a reveal under way counts as done, so a row that will be in view leaves it alone; unless
      // something else has moved the list since its last step, which ends it.
      if reveal != nil, abs(clip.bounds.minY - revealAt) >= 1 { stopReveal() }
      var shown = clip.bounds
      if let reveal { shown.origin.y = reveal.to }
      var y = shown.minY
      if row.minY < shown.minY { y = row.minY } else if row.maxY > shown.maxY { y = min(row.minY, row.maxY - shown.height) }
      y = max(0, min(y, stack.frame.height - shown.height))
      guard abs(y - shown.minY) > 0.25 else { return }
      shown = clip.bounds
      guard AnimationPolicy.app.enabled else {
        stopReveal()
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
        return
      }
      reveal = (shown.minY, y, CACurrentMediaTime())
      revealAt = shown.minY
      ShellPerfCounters.motion(Self.revealDuration)
      if revealLink == nil {
        let link = displayLink(target: RevealLinkProxy(self), selector: #selector(RevealLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        revealLink = link
      }
    }

    /// The display link's target (it keeps its target alive: this keeps the list weak).
    @MainActor
    private final class RevealLinkProxy: NSObject {
      weak var list: SentScroll?
      init(_ list: SentScroll) { self.list = list }
      @objc func tick(_ link: CADisplayLink) {
        guard let list else { return link.invalidate() }
        list.revealTick(link)
      }
    }

    fileprivate func revealTick(_ link: CADisplayLink) {
      guard let reveal else { return stopReveal() }
      let clip = scroll.contentView
      guard abs(clip.bounds.minY - revealAt) < 1 else { return stopReveal() }
      let u = min(1, max(0, (link.targetTimestamp - reveal.start) / Self.revealDuration))
      clip.scroll(to: NSPoint(x: 0, y: reveal.from + (reveal.to - reveal.from) * Self.easeOut(u)))
      scroll.reflectScrolledClipView(clip)
      revealAt = clip.bounds.minY
      if u >= 1 { stopReveal() }
    }

    private func stopReveal() {
      revealLink?.invalidate()
      revealLink = nil
      reveal = nil
    }

    /// SwiftUI's `.easeOut` (CAMediaTimingFunction's ease out, the cubic Bézier 0, 0, 0.58, 1) at time `u` of 0…1.
    static func easeOut(_ u: Double) -> Double {
      let x1 = 0.0, x2 = 0.58, y1 = 0.0, y2 = 1.0
      func bezier(_ t: Double, _ a: Double, _ b: Double) -> Double { 3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t }
      guard u > 0 else { return 0 }
      guard u < 1 else { return 1 }
      var lo = 0.0, hi = 1.0
      for _ in 0..<40 {
        let t = (lo + hi) / 2
        if bezier(t, x1, x2) < u { lo = t } else { hi = t }
      }
      return bezier((lo + hi) / 2, y1, y2)
    }
  }

  /// "Sent with it" and See everything.
  final class SentHeader: NSView, DialogContent {
    let label = Label(labelWithString: "Sent with it")
    let seeAll: LinkButton
    private let showsAll: Bool

    init(showsAll: Bool, seeEverything: @escaping () -> Void) {
      self.showsAll = showsAll
      seeAll = LinkButton("See everything", identifier: "report.seeEverything", action: seeEverything)
      super.init(frame: .zero)
      DewType.track(label, 12, weight: .semibold)
      label.textColor = .secondaryLabelColor
      addSubview(label)
      if showsAll { addSubview(seeAll) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// The row's height: its callout line (15 pt); 18 put "Sent with it" 1.5 pt and its rows 3 pt lower (measured on a
    /// test Mac).
    func height(for width: CGFloat, available: CGFloat) -> CGFloat { SentRow.line }

    override func layout() {
      super.layout()
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: -2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
      // The link's text ends at the row's end: the button's intrinsic width came out narrower than its 12 pt title and
      // cut it ("See everythi"); its title is centered, so 10 pt each side of the text's own width.
      let b = seeAll.intrinsicContentSize
      let tw = ceil(seeAll.attributedTitle.size().width)
      seeAll.frame = CGRect(x: bounds.width - tw - 10, y: (bounds.height - b.height) / 2, width: tw + 20, height: b.height)
    }
  }

  /// A part that goes, one row: its symbol in a 14 pt column (secondary), 8 pt, its title (one line, cut in the middle);
  /// a callout line tall (`line`), the symbol centered on it.
  final class SentRow: NSView, DialogContent {
    /// The rows' height: the callout line of their 12 pt text, so the rows sit 23 pt apart under `spacing: 8` (16
    /// spaced them 1 pt looser each).
    static let line: CGFloat = 15
    private let icon = StillLayer()
    private let label: NSTextField
    private let name: String
    private let wraps: Bool

    init(icon: String, title: String, secondary: Bool = false, wraps: Bool = false) {
      name = icon
      self.wraps = wraps
      label = wraps ? WrapLabel(wrappingLabelWithString: title) : Label(labelWithString: title)
      super.init(frame: .zero)
      wantsLayer = true
      self.icon.actions = ["contents": NSNull(), "frame": NSNull()]
      layer?.addSublayer(self.icon)
      DewType.track(label, 12)
      label.textColor = secondary ? .secondaryLabelColor : .labelColor
      label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingMiddle
      label.isSelectable = false
      addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The icon (a layer) to VoiceOver, made once.
    private var iconElement: NSAccessibilityElement?

    /// The row to VoiceOver: its icon (an image named as the symbol) and its text. An id set on the row
    /// (`report.slowFailed`) goes to both, as a container's id goes to the elements in it.
    override func accessibilityChildren() -> [Any]? {
      var children = AccessibilityFixes.unignored(super.accessibilityChildren() ?? [])
      if !icon.frame.isEmpty, let element = AccessibilityFixes.iconElement(.symbol(name), parent: self, frame: icon.frame, reuse: iconElement) {
        iconElement = element
        children.insert(element, at: 0)
      }
      return AccessibilityFixes.identified(accessibilityIdentifier(), children)
    }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      guard wraps else { return Self.line }
      label.preferredMaxLayoutWidth = width - 22
      return max(Self.line, ceil(label.intrinsicContentSize.height))
    }

    override func layout() {
      super.layout()
      if let image = SymbolImages.image(name, pointSize: 12, color: .secondaryLabelColor, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: icon)
        icon.frame = CGRect(x: 7 - image.size.width / 2, y: (Self.line - image.size.height) / 2, width: image.size.width, height: image.size.height)
      }
      label.preferredMaxLayoutWidth = bounds.width - 22
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 22 - 2, y: wraps ? 0 : (bounds.height - s.height) / 2, width: bounds.width - 20, height: wraps ? bounds.height : s.height)
    }
  }

  /// A checkbox row (`Toggle(...).toggleStyle(.checkbox)`), up to `lines` lines, with something after it (Show).
  final class Check: NSView, DialogContent {
    let box: NSButton
    var trailing: NSView? { didSet { oldValue?.removeFromSuperview(); if let trailing { addSubview(trailing) } } }
    private let lines: Int

    init(title: String, isOn: Bool, id: String, lines: Int, changed: @escaping (Bool) -> Void) {
      self.lines = lines
      let target = Target(changed)
      box = Checkbox(title: title, target: target, action: #selector(Target.run(_:)))
      super.init(frame: .zero)
      objc_setAssociatedObject(box, "dew.target", target, .OBJC_ASSOCIATION_RETAIN)
      box.state = isOn ? .on : .off
      DewType.track(box, 12)
      box.cell?.wraps = lines > 1
      box.cell?.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
      (box.cell as? NSButtonCell)?.usesSingleLineMode = lines == 1
      AccessibilityFixes.setIdentifier(id, on: box)
      ViewAnchors.tag(box, id)
      addSubview(box)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var trailingWidth: CGFloat { trailing.map { $0.intrinsicContentSize.width + 8 } ?? 0 }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      let size = box.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: width - trailingWidth, height: 1000)) ?? .zero
      let line: CGFloat = 16
      return min(max(line, ceil(size.height)), line * CGFloat(lines) + 2)
    }

    override func layout() {
      super.layout()
      let w = bounds.width - trailingWidth
      let size = box.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: w, height: bounds.height)) ?? .zero
      box.frame = CGRect(x: 0, y: 0, width: min(w, ceil(size.width)), height: bounds.height)
      if let trailing {
        let s = trailing.intrinsicContentSize
        trailing.frame = CGRect(x: box.frame.maxX + 8, y: (min(bounds.height, 16) - s.height) / 2, width: s.width, height: s.height)
      }
    }

    @MainActor private final class Target: NSObject {
      let changed: (Bool) -> Void
      init(_ changed: @escaping (Bool) -> Void) { self.changed = changed }
      @objc func run(_ sender: NSButton) { changed(sender.state == .on) }
    }
  }

  /// A caption under a row (caption, secondary, 22 pt in, wrapping).
  final class Caption: NSView, DialogContent {
    private let label: NSTextField
    init(_ text: String) {
      label = WrapLabel(wrappingLabelWithString: text)
      super.init(frame: .zero)
      DewType.track(label, 10)
      label.textColor = .secondaryLabelColor
      label.isSelectable = false
      addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      label.preferredMaxLayoutWidth = width - 22
      return ceil(label.intrinsicContentSize.height)
    }

    override func layout() {
      super.layout()
      label.frame = CGRect(x: 22 - 2, y: 0, width: bounds.width - 20, height: bounds.height)
    }
  }

  /// "Reading…" after the log's tick while it's read: a small spinner, 8 pt, the word (secondary).
  final class Reading: NSView {
    private let spinner = NSProgressIndicator()
    private let label = Label(labelWithString: "Reading…")

    init() {
      super.init(frame: .zero)
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.isIndeterminate = true
      spinner.startAnimation(nil)
      addSubview(spinner)
      DewType.track(label, 12)
      label.textColor = .secondaryLabelColor
      addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
      let s = label.intrinsicContentSize
      return NSSize(width: 16 + 8 + s.width - 4, height: 16)
    }

    override func layout() {
      super.layout()
      spinner.frame = CGRect(x: 0, y: (bounds.height - 16) / 2, width: 16, height: 16)
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 16 + 8 - 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }
  }

  /// A small spinner (14 pt column) and what it's doing.
  final class Working: NSView, DialogContent {
    private let spinner = NSProgressIndicator()
    private let label: NSTextField
    init(_ text: String, id: String?, secondary: Bool = false) {
      label = Label(labelWithString: text)
      super.init(frame: .zero)
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.isIndeterminate = true
      spinner.startAnimation(nil)
      addSubview(spinner)
      DewType.track(label, 12)
      label.textColor = secondary ? .secondaryLabelColor : .labelColor
      addSubview(label)
      if let id { setAccessibilityIdentifier(id); ViewAnchors.tag(self, id) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    func height(for width: CGFloat, available: CGFloat) -> CGFloat { DewType.height(16) }

    override func layout() {
      super.layout()
      spinner.frame = CGRect(x: 0, y: 0, width: 14, height: 14)
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 22 - 2, y: (bounds.height - s.height) / 2, width: min(s.width, bounds.width - 20), height: s.height)
    }
  }
}

// MARK: - The health chart

/// The last two hours of Dew's memory, CPU and energy, small, one chart each (ReportBundle.swift's `ReportHealthChart`,
/// whose Swift Charts area and line are drawn here in Core Graphics): three columns 14 pt apart, 46 pt tall; each its name
/// (caption, secondary) and its value now (monospaced digits), then the area (the accent at 18 %) under the line (the
/// accent, 1.2 pt, butt caps and miter joins: `StrokeStyle`'s own), the time across, up the area's automatic domain (0 and the
/// most, rounded out to a nice step, as Swift Charts does: `yDomain`). 22 pt in, under its tick. It follows the accent.
@MainActor
final class ReportHealthChart: NSView, DialogContent {
  private let app: AppState
  private let samples: [HealthSample]
  private var columns: [Column] = []
  private var observation: StateObservation?
  /// The accent as last read (layout reads this copy).
  private var accent: NSColor

  init(samples: [HealthSample], app: AppState) {
    self.app = app
    self.samples = samples
    accent = app.palette.accent
    super.init(frame: .zero)
    let rated = samples.filter { $0.interval > 0 }
    columns = [
      Column(title: "Memory", value: ByteCountFormatter.string(fromByteCount: Int64(samples.last?.footprint ?? 0), countStyle: .memory),
             points: samples.map { ($0.time, Double($0.footprint) / 1_073_741_824) }),
      Column(title: "CPU", value: "\(Int((rated.last?.cpu ?? 0).rounded())) %", points: rated.map { ($0.time, $0.cpu) }),
      Column(title: "Energy", value: Self.energyNow(rated), points: rated.map { ($0.time, Double($0.energy) / max(1, $0.interval)) }),
    ]
    for column in columns { addSubview(column) }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(columns.map { "\($0.title) \($0.value)" }.joined(separator: ", "))
    setAccessibilityIdentifier("report.healthChart")
    observation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in
      guard let self else { return }
      self.accent = self.app.palette.accent
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  func height(for width: CGFloat, available: CGFloat) -> CGFloat { DewType.height(46) }

  /// Swift Charts' automatic y domain for an area: including 0, its ends rounded out to a nice step
  /// (D3's `nice(count)`); an all-zero series gets 0…1.
  static func yDomain(_ values: [Double], count: Int = 5) -> ClosedRange<Double> {
    var lower = min(0, values.min() ?? 0)
    var upper = max(0, values.max() ?? 0)
    guard upper > lower, lower.isFinite, upper.isFinite else { return 0...1 }
    // D3's `nice`: round out to the tick step until it settles (at most 10 passes).
    var previous: Double?
    for _ in 0..<10 {
      let step = tickIncrement(lower, upper, count: count)
      if step == previous { break }
      previous = step
      if step > 0 {
        lower = (lower / step).rounded(.down) * step
        upper = (upper / step).rounded(.up) * step
      } else if step < 0 {
        lower = (lower * step).rounded(.up) / step
        upper = (upper * step).rounded(.down) / step
      } else {
        break
      }
    }
    return upper > lower ? lower...upper : 0...1
  }

  /// D3's `tickIncrement`: a step of 1, 2 or 5 × 10ⁿ giving about `count` ticks; negative for a fraction (its reciprocal).
  static func tickIncrement(_ start: Double, _ stop: Double, count: Int) -> Double {
    let step = (stop - start) / Double(max(1, count))
    let power = (log10(step)).rounded(.down)
    let error = step / pow(10, power)
    let factor: Double = error >= 7.0710678118654755 ? 10 : error >= 3.1622776601683795 ? 5 : error >= 1.4142135623730951 ? 2 : 1
    return power >= 0 ? factor * pow(10, power) : -pow(10, -power) / factor
  }

  /// Energy has no unit yet (the kernel's billed energy): now against the two hours' average.
  static func energyNow(_ rated: [HealthSample]) -> String {
    let rates = rated.map { Double($0.energy) / max(1, $0.interval) }
    guard let last = rates.last, !rates.isEmpty else { return "–" }
    let average = rates.reduce(0, +) / Double(rates.count)
    guard average > 0 else { return "–" }
    return "\(String(format: "%.1f", last / average))× avg"
  }

  override func layout() {
    super.layout()
    let x0: CGFloat = 22
    let w = (bounds.width - x0 - 2 * 14) / 3
    for (index, column) in columns.enumerated() {
      column.accent = accent
      column.frame = CGRect(x: x0 + CGFloat(index) * (w + 14), y: 0, width: max(0, w), height: bounds.height)
    }
  }

  final class Column: NSView {
    let title: String
    let value: String
    private let points: [(Date, Double)]
    private let titleLabel: NSTextField
    private let valueLabel: NSTextField
    private let area = StillShapeLayer()
    private let line = StillShapeLayer()
    var accent: NSColor = .controlAccentColor { didSet { needsLayout = true } }

    init(title: String, value: String, points: [(Date, Double)]) {
      self.title = title
      self.value = value
      self.points = points
      titleLabel = Label(labelWithString: title)
      valueLabel = Label(labelWithString: value)
      super.init(frame: .zero)
      wantsLayer = true
      DewType.track(titleLabel, 10)
      titleLabel.textColor = .secondaryLabelColor
      DewType.track(valueLabel, 10, design: .monospacedDigit)
      addSubview(titleLabel)
      addSubview(valueLabel)
      for l in [area, line] {
        l.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "frame": NSNull()]
        layer?.addSublayer(l)
      }
      line.fillColor = nil
      line.lineWidth = 1.2
      line.lineCap = .butt
      line.lineJoin = .miter
      line.miterLimit = 10
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let ts = titleLabel.intrinsicContentSize, vs = valueLabel.intrinsicContentSize
      titleLabel.frame = CGRect(x: -2, y: 0, width: ts.width, height: ts.height)
      valueLabel.frame = CGRect(x: bounds.width - vs.width + 2, y: 0, width: vs.width, height: vs.height)
      let plot = CGRect(x: 0, y: max(ts.height, vs.height) + 2, width: bounds.width, height: max(0, bounds.height - max(ts.height, vs.height) - 2))
      area.frame = bounds
      line.frame = bounds
      area.fillColor = accent.opacity(0.18).cgColor(in: appearance)
      line.strokeColor = accent.cgColor(in: appearance)
      guard let first = points.first?.0, let last = points.last?.0, points.count > 1 else {
        area.path = nil
        line.path = nil
        return
      }
      let span = max(1, last.timeIntervalSince(first))
      let domain = ReportHealthChart.yDomain(points.map(\.1))
      let range = domain.upperBound - domain.lowerBound
      func at(_ p: (Date, Double)) -> CGPoint {
        CGPoint(x: plot.minX + CGFloat(p.0.timeIntervalSince(first) / span) * plot.width,
                y: plot.maxY - CGFloat((p.1 - domain.lowerBound) / range) * plot.height)
      }
      let zero = plot.maxY - CGFloat((0 - domain.lowerBound) / range) * plot.height
      let stroke = CGMutablePath()
      stroke.move(to: at(points[0]))
      for p in points.dropFirst() { stroke.addLine(to: at(p)) }
      let fill = CGMutablePath()
      fill.addPath(stroke)
      fill.addLine(to: CGPoint(x: at(points[points.count - 1]).x, y: zero))
      fill.addLine(to: CGPoint(x: at(points[0]).x, y: zero))
      fill.closeSubpath()
      area.path = fill
      line.path = stroke
    }
  }
}

// MARK: - Your reports

/// `.reports`: what the person has sent, newest change first (`ReportsModalView`); a report opens its thread in place
/// (`ReportThreadView`). Both are wide dialogs.
@MainActor
final class Reports: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private var open: String?
  private var loading = true
  private var shown: NSView?
  private var observation: StateObservation?

  private var store: ReportsStore? { env.backend?.reports }

  init(env: CommandEnvironment, app: AppState, code: String?) {
    self.env = env
    self.app = app
    open = code
    super.init(frame: .zero)
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.store?.reports
      _ = self.env.backend?.account.isSignedIn
    }, changed: { [weak self] _ in if self?.open == nil { self?.show() } })
    show()
    Task { [weak self] in
      await self?.store?.refresh()
      self?.loading = false
      if self?.open == nil { self?.show() }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { shown?.fittingSize ?? NSSize(width: WideDialog.width, height: 200) }

  private func show() {
    shown?.removeFromSuperview()
    let view: NSView = open.map { code in
      ReportThread(env: env, app: app, code: code) { [weak self] in
        self?.open = nil
        self?.show()
      }
    } ?? list()
    addSubview(view)
    shown = view
    needsLayout = true
    superview?.needsLayout = true
  }

  override func layout() {
    super.layout()
    shown?.frame = bounds
  }

  private func list() -> NSView {
    let content = ListContent()
    if env.backend?.account.isSignedIn != true {
      content.message = reportLabel("Sign in to see your reports.", size: 13, color: .secondaryLabelColor)
    } else if let reports = store?.reports, !reports.isEmpty {
      let scroll = CappedScroll(cap: 330)
      scroll.stack.spacing = 2
      scroll.stack.rows = reports.map { report in
        Row(report: report) { [weak self] in
          self?.open = report.code
          self?.show()
        }
      }
      content.list = scroll
    } else {
      let label = reportLabel(loading ? "Looking…" : "Nothing sent yet. Report a problem or suggest an idea, and it shows here.",
                              size: 13, color: .secondaryLabelColor)
      AccessibilityFixes.setIdentifier("reports.empty", on: label)
      content.message = label
    }
    let env = self.env
    // Report a problem is the card's one filled action; Suggest an idea the neutral key beside it (no esc cap: Esc closes
    // the card, it doesn't suggest an idea). Design rule K3: side by side, one width, trailing.
    let idea = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Suggest an idea", role: .cancelAction, testID: "reports.suggestIdea",
                                                                          shortcutEnabled: false) {
      env.modals.present(.report(ReportRequest(kind: .idea)))
    })
    idea.showsKeys = false
    content.buttons = [
      idea,
      PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Report a problem", role: .mainAction, testID: "reports.reportProblem",
                                                                 shortcutEnabled: false) {
        env.modals.present(.report(ReportRequest(kind: .problem)))
      }),
    ]
    let dialog = WideDialog(app: app, title: "Your reports", iconSpec: .symbol("tray.full.fill"),
                                text: "What you've sent, and what the Dew team says. Open one to read it or answer.",
                                content: content, identifier: "reports.list")
    // The card closes with its ✕ (and Esc, and a click outside): no Done beside its two actions.
    dialog.onClose(identifier: "reports.close") { env.modals.dismiss() }
    content.escape = { env.modals.dismiss() }
    return dialog
  }

  /// The list's content: a message or the rows (14 pt apart), then the buttons (Report a problem, Suggest an idea). Esc
  /// closes it, as its ✕ does.
  final class ListContent: NSView, DialogContent {
    var message: WrappingLabel? { didSet { if let message { addSubview(message) } } }
    var list: CappedScroll? { didSet { if let list { addSubview(list) } } }
    var buttons: [PromptCard.ActionButton] = [] { didSet { buttons.forEach(addSubview) } }
    /// Esc: the card's ✕.
    var escape: (() -> Void)?
    private var monitor: Any?
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, event.window === self.window, event.matches(keyCapTokens: ["esc"]) else { return event }
        self.escape?()
        return nil
      }
    }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      let top = message?.height(for: width, available: available) ?? list?.height(for: width, available: available) ?? 0
      return top + 14 + PromptCard.ActionButton.height
    }

    override func layout() {
      super.layout()
      let width = bounds.width
      var y: CGFloat = 0
      if let message {
        let h = message.height(for: width, available: .greatestFiniteMagnitude)
        message.frame = CGRect(x: -2, y: y, width: width + 4, height: h)
        y += h
      }
      if let list {
        let h = list.height(for: width, available: bounds.height)
        list.frame = CGRect(x: 0, y: y, width: width, height: h)
        y += h
      }
      y += 14
      // The modals' row (`ModalButtonRow`), by role, each as wide as the widest (at least 128 pt in a card,
      // design rule K3).
      let one = max(128, buttons.map(\.naturalWidth).max() ?? 0)
      if let frames = ModalButtonRow.frames(widths: buttons.map { _ in one }, roles: buttons.map(\.role), x: 0, inner: width,
                                                              y: y, height: PromptCard.ActionButton.height) {
        for (button, frame) in zip(buttons, frames) { button.frame = frame }
        return
      }
      var x: CGFloat = 0
      for button in buttons {
        let w = button.naturalWidth
        button.frame = CGRect(x: x, y: y, width: w, height: PromptCard.ActionButton.height)
        x += w + 8
      }
    }
  }

  /// A report in the list (`ReportRow`): the unread dot (7 pt, the accent), its title (semibold while unread) and "DEW-12 ·
  /// status · when" (callout, secondary), a chevron (caption semibold, tertiary); 8 × 7 pt in, primary at 6 % hovered (r8).
  final class Row: NSView, DialogContent {
    /// Takes the first click into a window that isn't key (`StandardButton`'s note).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let report: DewReport
    private let action: () -> Void
    private let dot = StillLayer()
    private let title = Label(labelWithString: "")
    private let detail = Label(labelWithString: "")
    private let chevron = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(report: DewReport, action: @escaping () -> Void) {
      self.report = report
      self.action = action
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 8
      layer?.cornerCurve = .continuous
      for l in [dot, chevron] { l.actions = ["frame": NSNull(), "contents": NSNull(), "backgroundColor": NSNull()]; layer?.addSublayer(l) }
      dot.cornerRadius = 3.5
      title.stringValue = report.title
      DewType.track(title, 13, weight: report.unread ? .semibold : .regular)
      title.lineBreakMode = .byTruncatingTail
      detail.stringValue = "\(report.code) · \(report.statusTitle(currentBuild: AppVersion.build())) · \(report.updated.formatted(.relative(presentation: .named)))"
      DewType.track(detail, 12)
      detail.textColor = .secondaryLabelColor
      detail.lineBreakMode = .byTruncatingTail
      addSubview(title)
      addSubview(detail)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(report.title)
      setAccessibilityIdentifier("reports.row.\(report.code)")
      ViewAnchors.tag(self, "reports.row.\(report.code)")
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      7 + ceil(title.intrinsicContentSize.height) + 2 + ceil(detail.intrinsicContentSize.height) + 7
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      layer?.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.06 : 0).cgColor(in: appearance)
      dot.backgroundColor = (report.unread ? NSColor.controlAccentColor : .clear).cgColor(in: appearance)
      dot.frame = CGRect(x: 8, y: 7 + 6, width: 7, height: 7)
      let x: CGFloat = 8 + 7 + 10
      let ts = title.intrinsicContentSize, ds = detail.intrinsicContentSize
      var chevronWidth: CGFloat = 0
      if let image = SymbolImages.image("chevron.right", pointSize: 10, weight: .semibold, color: .tertiaryLabelColor, appearance: appearance,
                                       scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: chevron)
        chevron.frame = CGRect(x: bounds.width - 8 - image.size.width, y: 7 + 4, width: image.size.width, height: image.size.height)
        chevronWidth = image.size.width + 10
      }
      let w = max(0, bounds.width - x - 8 - chevronWidth)
      title.frame = CGRect(x: x - 2, y: 7, width: min(ts.width, w + 4), height: ts.height)
      detail.frame = CGRect(x: x - 2, y: 7 + ts.height + 2, width: min(ds.width, w + 4), height: ds.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    /// In the list's scroll its hover is read from where the pointer is (`ScrollHoverRows`): a scroll moves rows under a
    /// still pointer, and AppKit's entry and exit for them come late, out of order or not at all.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      ScrollHoverRows.attach(self) { [weak self] on in self?.setHover(on) }
    }

    private func setHover(_ on: Bool) {
      guard hovering != on else { return }
      hovering = on
      needsLayout = true
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: true) { setHover($0) } }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: false) { setHover($0) } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { action() } }
    override func accessibilityPerformPress() -> Bool { action(); return true }
  }
}

/// One report (`ReportThreadView`): its status in the person's words, what they wrote, the thread, the crash report sent
/// with it (Delete it), and a field to answer; ‹ Your reports and Done.
@MainActor
final class ReportThread: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private let code: String
  private let back: () -> Void
  private var thread: DewAPIClient.ReportThread?
  private var sending = false
  private var error: String?
  private var dialog: WideDialog!
  private let content = Content()
  /// The report as the store has it, followed until its thread loads (the store's copy stands in while `thread` is
  /// nil).
  private var reportObservation: StateObservation?

  private var store: ReportsStore? { env.backend?.reports }
  private var report: DewReport? { thread?.ticket ?? store?.reports.first { $0.code == code } }
  /// Pictures and recordings waiting to go with the answer (`ReportMediaStrip` over the field), and how much of them has
  /// gone while they upload.
  fileprivate let media = ReportMediaDraft()
  fileprivate var mediaStrip: ReportMediaStrip!
  private var dropOutline: ReportDropOutline!
  fileprivate var uploaded: Double?

  init(env: CommandEnvironment, app: AppState, code: String, back: @escaping () -> Void) {
    self.env = env
    self.app = app
    self.code = code
    self.back = back
    super.init(frame: .zero)
    content.owner = self
    mediaStrip = ReportMediaStrip(app: app, draft: media, addLink: false, id: "report.thread.media")
    media.changed = { [weak self] in
      guard let self else { return }
      self.mediaStrip.show()
      self.content.updateSend()
      self.content.relayout()
    }
    dropOutline = ReportDropOutline(host: self, app: app)
    dropOutline.draft = media
    // An answer that didn't go, opened again by its toast's Try again: its words and its pictures and recordings.
    let retried = ReportRetry.take("thread.\(code)", store: env.backend?.reports)
    media.adopt(retried.media)
    if let answer = retried.answer { content.field.stringValue = answer }
    rebuild()
    let code = self.code
    reportObservation = StateObservation(value: { [weak self] in self?.store?.reports.first { $0.code == code } }, changed: { [weak self] _ in
      guard let self, self.thread == nil else { return }
      self.rebuild()
    })
    error = Self.deleteFailed.removeValue(forKey: code)
    Task { [weak self] in await self?.load() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { dialog.fittingSize }

  override func layout() {
    super.layout()
    dialog.frame = bounds
    dropOutline.place(bounds)
  }

  // A drop of pictures or movies anywhere on the thread goes with the answer.
  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { canAnswer ? dropOutline.entered(sender) : [] }
  override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { canAnswer ? dropOutline.updated(sender) : [] }
  override func draggingExited(_ sender: (any NSDraggingInfo)?) { dropOutline.exited() }
  // Pointer action: report-attach-drop
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { canAnswer && dropOutline.perform(sender, into: media) }
  override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { media.previewing }
  override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { media.beginPreview(panel) }
  override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { media.endPreview(panel) }

  /// The answer field is there (the report has loaded).
  private var canAnswer: Bool { report != nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window == nil else { return }
    // Closed while the answer goes: it goes on and says how it went; its copies go once it's done.
    if !sending { media.close() }
  }

  private func rebuild() {
    let reply = content.field.stringValue
    // Typing in the field when the thread arrives: the field keeps the keys (and where the cursor was).
    let editing = content.field.currentEditor()
    let selection = editing?.selectedRange
    dialog?.removeFromSuperview()
    dialog = WideDialog(app: app, title: report?.title ?? code,
                            iconSpec: .symbol(report?.kind == .idea ? "lightbulb.fill" : "exclamationmark.bubble.fill"),
                            content: content, identifier: "report.thread")
    dialog.handsIdentifier = true
    // A way back to the list above the title, and the card's ✕ on its line (Esc and a click outside close it too).
    let backLink = LinkButton("Your reports", identifier: "report.thread.back", symbol: "chevron.left", neutral: true) { [weak self] in self?.goBack() }
    ViewAnchors.tag(backLink, "report.thread.back")
    dialog.backLink = backLink
    dialog.onClose(identifier: "report.thread.close") { [weak self] in self?.done() }
    addSubview(dialog)
    content.build(report: report, messages: thread?.messages ?? [], error: error, sending: sending)
    content.field.stringValue = reply
    content.sending = sending
    content.updateSend()
    needsLayout = true
    superview?.needsLayout = true
    // The layer sizes the card from its content's `fittingSize` when it lays out (`WorkspaceAndReportModals.frame`): a
    // thread that arrives after the card opened (its replies, their Show me) has it lay out again, or the card keeps
    // its first height and the thread runs out past it.
    sequence(first: self as NSView, next: \.superview).first { $0 is ModalLayer }?.needsLayout = true
    if editing != nil, let window {
      window.makeFirstResponder(content.field)
      if let selection { content.field.currentEditor()?.selectedRange = selection }
    }
  }

  private func load() async {
    guard let store else { return }
    do { thread = try await store.thread(code) } catch { self.error = DewAPIError.from(error).errorDescription }
    rebuild()
  }

  fileprivate func sendReply() {
    let trimmed = content.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let files = media.items
    // ⏎ in the field comes here too: the same limit as the Send button. Pictures or recordings alone are an answer.
    guard let store, !sending, media.preparing == 0, !trimmed.isEmpty || !files.isEmpty, DewReportLimits.length(trimmed) <= DewReportLimits.reply else {
      return
    }
    sending = true
    uploaded = files.isEmpty ? nil : 0
    media.locked = true
    error = nil
    rebuild()
    // Held until it's done: an answer goes on when the thread closes.
    Task { [self] in
      do {
        thread = try await store.reply(code, text: trimmed, media: files) { [weak self] part in
          guard let self, let shown = self.uploaded, (part * 100).rounded(.down) != (shown * 100).rounded(.down) else { return }
          self.uploaded = part
          self.content.showProgress(part)
        }
        content.field.stringValue = ""
        media.clear()
      } catch {
        let message = DewAPIError.from(error).errorDescription
        self.error = message
        // Closed meanwhile: what went wrong shows where the person is.
        if window == nil {
          let code = self.code, env = self.env
          ReportRetry.offer(env: env, title: "Answer not sent", message: ReportRetry.words(error), key: "thread.\(code)", media: media.handOver(),
                            answer: trimmed) {
            env.modals.present(.reports(code: code))
          }
        }
      }
      sending = false
      uploaded = nil
      media.locked = false
      if window == nil { media.close() } else { rebuild() }
    }
  }

  /// The paperclip by Send: an Open panel for pictures and movies.
  fileprivate func chooseMedia() { media.choose(in: window) }

  /// A failed Delete's words, by report: the thread made again after the question shows them in its error line
  /// (design rule K27).
  private static var deleteFailed: [String: String] = [:]

  /// Delete all files asks first (the shared dialog, destructive: design rule K8), in the thread's place. Delete takes
  /// them, then the thread comes back without them (or with why it couldn't, design rule K27); Cancel brings it back as
  /// it was.
  fileprivate func deleteAttachments() {
    guard let store, !sending else { return }
    let env = self.env, code = self.code
    // The answer being written waits while the question takes the thread's place: the thread made again (after Delete,
    // Cancel, or opened later) takes it back, words and pictures (`ReportRetry.take`).
    ReportRetry.park("thread.\(code)", media: media.handOver(), answer: content.field.stringValue)
    let one = (report?.attachments.count ?? 0) <= 1
    let back = { @MainActor in env.modals.present(.reports(code: code)) }
    env.modals.present(.modalAlert(ModalContent(
      title: one ? "Delete the file?" : "Delete all files?", icon: .symbol("trash.fill"),
      text: "The Dew team won't see \(one ? "it" : "them") any more. This can't be undone.",
      buttons: [
        ModalButton(title: "Delete", style: .mildDanger) {
          Task { @MainActor in
            do { _ = try await store.deleteAttachments(code) } catch {
              ReportThread.deleteFailed[code] = ReportRetry.words(error, otherwise: "The files couldn't be deleted. Try again.")
            }
            back()
          }
        },
        ModalButton(title: "Cancel", style: .cancelAction) { back() },
      ], destructive: true), large: false))
  }

  /// Why the last Show me pressed couldn't play, under its message's buttons.
  fileprivate var showRefusal: (message: Int, line: String)?

  /// `message`: the reply the button is under, where a line saying why it can't play goes.
  fileprivate func showMe(_ show: DewReportShow, message index: Int) {
    if let line = ReportShowPlayer.play(show, app: app, env: env) {
      showRefusal = (index, line)
      rebuild()
    } else {
      showRefusal = nil
    }
  }

  fileprivate func goBack() { back() }
  fileprivate func done() { env.modals.dismiss() }

  /// The thread's content, 14 pt apart.
  final class Content: NSView, DialogContent, NSTextFieldDelegate {
    weak var owner: ReportThread?
    private var parts: [NSView] = []
    let field = NSTextField()
    private var sendButton: ComposerSendButton?
    private var clipTip: ToolTip?
    /// "Sending…" under the box while an answer goes (how far its pictures and recordings have got is the strip's bar).
    private let sendingLine = reportLabel("Sending…", size: 12, color: Settings.secondaryText)
    private var scroll: CappedScroll?
    private var monitor: Any?

    override init(frame: NSRect) {
      super.init(frame: frame)
      DewType.track(field, 13)
      field.isBordered = false
      field.drawsBackground = false
      field.focusRingType = .none
      field.usesSingleLineMode = false
      field.cell?.wraps = true
      field.cell?.isScrollable = false
      // As many lines as it has: the box grows to `Answer.maxLines`, then the field scrolls while it's edited.
      field.maximumNumberOfLines = 0
      field.delegate = self
      AccessibilityFixes.setIdentifier("report.thread.reply", on: field)
      ViewAnchors.tag(field, "report.thread.reply")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, event.window === self.window else { return event }
        if event.matches(keyCapTokens: ["esc"]) {
          self.owner?.done()
          return nil
        }
        // ⌘↩ in the answer field sends, as ↩ does.
        if event.matches(keyCapTokens: ["command", "return"]), self.field.currentEditor() != nil {
          self.owner?.sendReply()
          return nil
        }
        // ⌘V in the answer field with pictures or files on the clipboard adds them (words paste as words).
        if event.matches(keyCapTokens: ["command", "v"]), self.field.currentEditor() != nil, let owner = self.owner,
           ReportMediaDraft.accepts(.general) {
          owner.media.add(.general)
          return nil
        }
        return event
      }
    }

    var sending = false

    /// Send at full strength only with something to send within the limit (words, or pictures and recordings ready);
    /// at half otherwise.
    func updateSend() {
      let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      let media = owner?.media
      let nothing = trimmed.isEmpty && (media?.items.isEmpty ?? true)
      let off = sending || nothing || (media?.preparing ?? 0) > 0 || DewReportLimits.length(trimmed) > DewReportLimits.reply
      guard let sendButton else { return }
      // The Agents hub's Send: on in the accent when there's something to send, at half strength (and deaf) when not.
      sendButton.update(stops: false, enabled: !off, tip: "Send")
    }

    /// How much of the pictures and recordings has gone while they upload: the strip's bar over the answer (design rule
    /// K26). The line under the box keeps saying "Sending…", so nothing moves.
    func showProgress(_ part: Double) {
      owner?.mediaStrip.progress = part < 1 ? part : nil
    }

    /// Send at the box's end (the Agents hub's, `ComposerSendButton`): ↩ and ⌘↩ in the field do the same.
    private func makeSend(app: AppState, owner: ReportThread) -> ComposerSendButton {
      let send = ComposerSendButton(app: app)
      send.sendID = "report.thread.send"
      send.action = { [weak owner] in owner?.sendReply() }
      return send
    }

    /// The card and the layer lay out again (the field grew, a chip came or went).
    func relayout() {
      var view: NSView? = self
      for _ in 0..<5 { view?.needsLayout = true; view = view?.superview }
    }

    func controlTextDidChange(_ obj: Notification) {
      updateSend()
      // The field grows to four lines.
      relayout()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      if selector == #selector(NSResponder.insertNewline(_:)) {
        owner?.sendReply()
        return true
      }
      return false
    }

    func build(report: DewReport?, messages: [DewReportMessage], error: String?, sending: Bool) {
      for part in parts { part.removeFromSuperview() }
      parts = []
      scroll = nil
      guard let owner else { return }
      let app = owner.app
      if let report {
        let build = AppVersion.build()
        let status = reportLabel("\(report.code) · \(report.statusTitle(currentBuild: build))", size: 13, weight: .semibold)
        AccessibilityFixes.setIdentifier("report.thread.status", on: status)
        let statusDetail = reportLabel(report.statusDetail(currentBuild: build), size: 12, color: .secondaryLabelColor)
        let head = Pair(top: status, bottom: statusDetail, spacing: 2)
        parts.append(head)
        let bubbles = CappedScroll(cap: 260)
        bubbles.stack.spacing = 10
        var rows: [NSView] = [Bubble(author: "You", text: report.text, date: report.created, mine: true)]
        for (index, message) in messages.enumerated() {
          rows.append(Bubble(author: message.author == .dew ? "Dew team" : "You", text: message.text, date: message.date, mine: message.author == .person,
                             files: message.files))
          // A Dew team reply's Show me (`ReportShow`): the buttons this version can do, a line for any it can't.
          if message.author == .dew, !message.show.isEmpty {
            let known = message.knownShow
            let buttons = known.enumerated().map { i, show in
              PromptCard.ActionButton(app: app, raised: true, spec: .init(
                title: ReportShow.buttonTitle(show, among: known.count, guideTitle: { id in Guide.bundled().first { $0.id == id }?.title }),
                role: .cancelAction, testID: "report.thread.show.\(index).\(i)", shortcutEnabled: false, symbol: "scope") { [weak owner] in
                owner?.showMe(show, message: index)
              })
            }
            var lines: [String] = []
            if known.count < message.show.count { lines.append(ReportShowPlayer.updateLine) }
            if let refused = owner.showRefusal, refused.message == index { lines.append(refused.line) }
            rows.append(ShowRow(buttons: buttons, lines: lines, identifier: "report.thread.show.\(index)"))
          }
        }
        bubbles.stack.rows = rows
        scroll = bubbles
        parts.append(bubbles)
        // What was sent with the report: each picture and recording, then Dew's crash report; under them, Delete all files
        // takes back every file, a reply's too (it asks first).
        var lines = report.attachments.filter { $0.isMedia && !$0.reply }.map { AttachmentRow.words($0) }
        if let crash = report.attachments.first(where: { $0.kind == "crash" }) {
          lines.append("Crash report sent (\(ByteCountFormatter.string(fromByteCount: Int64(crash.bytes), countStyle: .file)))")
        }
        for line in lines { parts.append(AttachmentRow(text: line)) }
        // Not while an answer goes (its pictures are uploading).
        if !lines.isEmpty, !sending {
          parts.append(DeleteRow(title: report.attachments.count > 1 ? "Delete all files" : "Delete the file") { [weak owner] in owner?.deleteAttachments() })
        }
        // Over the answer: nothing (and no gap) until a picture or recording is added.
        parts.append(owner.mediaStrip)
        field.placeholderString = report.status == .needsInfo ? "Answer the Dew team" : "Add to it"
        // One message box: the field, then the paperclip and Send on its last line.
        let answer = Answer(field: field)
        let send = makeSend(app: app, owner: owner)
        owner.mediaStrip.progress = sending ? owner.uploaded.flatMap { $0 < 1 ? $0 : nil } : nil
        answer.send = send
        let clip = BasicButton(symbol: "paperclip", pointSize: DewType.icon(15), color: .secondaryLabelColor)
        clip.action = { [weak owner] in owner?.chooseMedia() }
        clip.isEnabled = !sending
        clip.setAccessibilityLabel("Add a screenshot or recording")
        clip.setAccessibilityIdentifier("report.thread.media.add")
        ViewAnchors.tag(clip, "report.thread.media.add")
        clipTip = ToolTip(on: clip, app: app, text: { "Add a screenshot or recording" })
        answer.clip = clip
        sendButton = send
        parts.append(answer)
        if sending {
          AccessibilityFixes.setIdentifier("report.thread.sending", on: sendingLine)
          parts.append(sendingLine)
        }
      } else {
        parts.append(reportLabel("Looking…", size: 13, color: .secondaryLabelColor))
      }
      if let error {
        let label = reportLabel(error, size: 13, color: .alertRed)
        AccessibilityFixes.setIdentifier("report.thread.error", on: label)
        parts.append(label)
      }
      parts.forEach(addSubview)
      needsLayout = true
    }

    private func h(_ view: NSView, _ width: CGFloat) -> CGFloat {
      (view as? DialogContent)?.height(for: width, available: .greatestFiniteMagnitude) ?? view.fittingSize.height
    }

    /// A part with nothing to show (the pictures' strip, empty) takes no room and no gap.
    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      let heights = parts.map { h($0, width) }.filter { $0 > 0 }
      return heights.reduce(0, +) + 14 * CGFloat(max(0, heights.count - 1))
    }

    override func layout() {
      super.layout()
      var y: CGFloat = 0
      for part in parts {
        let height = h(part, bounds.width)
        part.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
        if height > 0 { y += height + 14 }
      }
    }
  }

  /// Two labels stacked.
  final class Pair: NSView, DialogContent {
    private let top: WrappingLabel, bottom: WrappingLabel, spacing: CGFloat
    init(top: WrappingLabel, bottom: WrappingLabel, spacing: CGFloat) {
      self.top = top; self.bottom = bottom; self.spacing = spacing
      super.init(frame: .zero)
      addSubview(top)
      addSubview(bottom)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      top.height(for: width, available: available) + spacing + bottom.height(for: width, available: available)
    }
    override func layout() {
      super.layout()
      let a = top.height(for: bounds.width, available: .greatestFiniteMagnitude)
      top.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: a)
      bottom.frame = CGRect(x: -2, y: a + spacing, width: bounds.width + 4, height: bottom.height(for: bounds.width, available: .greatestFiniteMagnitude))
    }
  }

  /// A message (`ReportBubble`): "Author · date" (caption, secondary), 3 pt, the text (selectable, wrapping); 10 pt in, on
  /// primary at 5 % (the person's) or the accent at 10 % (the Dew team's), r10.
  final class Bubble: NSView, DialogContent {
    private let head: NSTextField
    private let body: NSTextField
    private let mine: Bool
    /// A reply's pictures and recordings, a line each under its words.
    private var fileRows: [AttachmentRow] = []
    init(author: String, text: String, date: Date, mine: Bool, files: [DewReport.Attachment] = []) {
      head = Label(labelWithString: "\(author) · \(date.formatted(date: .abbreviated, time: .shortened))")
      // An answer that was pictures or recordings alone, once Delete files took them, says so (the server refuses one
      // without either).
      let filesGone = text.isEmpty && files.isEmpty
      // `Text(text).textSelection(.enabled)`.
      let words = WrapLabel(wrappingLabelWithString: filesGone ? "Files deleted" : text)
      words.selectsText = !filesGone
      body = words
      self.mine = mine
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 10
      layer?.cornerCurve = .continuous
      DewType.track(head, 10)
      head.textColor = .secondaryLabelColor
      DewType.track(body, 13)
      if filesGone { body.textColor = Settings.secondaryText }
      body.isHidden = text.isEmpty && !filesGone
      addSubview(head)
      addSubview(body)
      fileRows = files.map { AttachmentRow(text: AttachmentRow.words($0)) }
      fileRows.forEach(addSubview)
    }

    private var filesHeight: CGFloat { fileRows.isEmpty ? 0 : CGFloat(fileRows.count) * 16 + CGFloat(fileRows.count - 1) * 4 }
    private func bodyHeight(_ width: CGFloat) -> CGFloat {
      guard !body.isHidden else { return 0 }
      body.preferredMaxLayoutWidth = width - 20
      return ceil(body.intrinsicContentSize.height)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      let words = bodyHeight(width)
      let files = filesHeight
      return 10 + ceil(head.intrinsicContentSize.height) + 3 + words + (words > 0 && files > 0 ? 6 : 0) + files + 10
    }
    override func layout() {
      super.layout()
      layer?.backgroundColor = (mine ? NSColor.labelColor.opacity(0.05) : NSColor.controlAccentColor.opacity(0.10)).cgColor(in: effectiveAppearance)
      let hs = head.intrinsicContentSize
      head.frame = CGRect(x: 10 - 2, y: 10, width: min(hs.width, bounds.width - 16), height: hs.height)
      let words = bodyHeight(bounds.width)
      body.frame = CGRect(x: 10 - 2, y: 10 + hs.height + 3, width: bounds.width - 16, height: words)
      var y = 10 + hs.height + 3 + words + (words > 0 ? 6 : 0)
      for row in fileRows {
        row.frame = CGRect(x: 10, y: y, width: bounds.width - 20, height: 16)
        y += 16 + 4
      }
    }
  }

  /// A Dew team reply's Show me buttons (design rule K3): side by side, 8 apart, at one width (the widest title's, at
  /// least 128 pt, at most a share of the row), at the row's trailing end; never stacked or wrapped. A quiet line for a
  /// button this version can't do, or one that couldn't play, goes above them, trailing too (design rule W4: no caption
  /// under a button).
  final class ShowRow: NSView, DialogContent {
    static let minWidth: CGFloat = 128
    static let gap: CGFloat = 8
    private let buttons: [PromptCard.ActionButton]
    private let labels: [WrappingLabel]
    init(buttons: [PromptCard.ActionButton], lines: [String], identifier: String) {
      self.buttons = buttons
      labels = lines.map { reportLabel($0, size: 12, color: .secondaryLabelColor) }
      super.init(frame: .zero)
      // Their titles centered in one width, not 15 pt in at each one's own (`inRow`).
      buttons.forEach { $0.inRow = false; addSubview($0) }
      for label in labels {
        label.alignment = .right
        addSubview(label)
        AccessibilityFixes.setIdentifier("\(identifier).line", on: label)
        ViewAnchors.tag(label, "\(identifier).line")
      }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// The buttons' one width in a row `width` wide.
    private func buttonWidth(_ width: CGFloat) -> CGFloat {
      guard !buttons.isEmpty else { return 0 }
      let n = CGFloat(buttons.count)
      let share = floor((width - Self.gap * (n - 1)) / n)
      return min(share, max(Self.minWidth, ceil(buttons.map(\.idealWidth).max() ?? 0)))
    }

    private func linesHeight(_ width: CGFloat) -> CGFloat {
      labels.reduce(0) { $0 + ($0 > 0 ? 2 : 0) + $1.height(for: width, available: .greatestFiniteMagnitude) }
    }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      let lines = linesHeight(width)
      let row = buttons.isEmpty ? 0 : PromptCard.ActionButton.height
      return lines + (lines > 0 && row > 0 ? 6 : 0) + row
    }

    override func layout() {
      super.layout()
      var y: CGFloat = 0
      for label in labels {
        if y > 0 { y += 2 }
        let h = label.height(for: bounds.width, available: .greatestFiniteMagnitude)
        label.frame = CGRect(x: -2, y: y, width: bounds.width + 4, height: h)
        y += h
      }
      if y > 0, !buttons.isEmpty { y += 6 }
      let w = buttonWidth(bounds.width)
      var x = bounds.width - (w * CGFloat(buttons.count) + Self.gap * CGFloat(max(0, buttons.count - 1)))
      for button in buttons {
        button.frame = CGRect(x: x, y: y, width: w, height: PromptCard.ActionButton.height)
        x += w + Self.gap
      }
    }
  }

  /// Delete all files (Delete the file, for one), on its own line under the files: a text action in a row (`.tabText`).
  final class DeleteRow: NSView, DialogContent {
    private let button: TabActionIconButton
    init(title: String, action: @escaping () -> Void) {
      button = TabActionIconButton(title: title)
      super.init(frame: .zero)
      button.action = action
      button.setAccessibilityIdentifier("report.thread.deleteAttachments")
      ViewAnchors.tag(button, "report.thread.deleteAttachments")
      addSubview(button)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    func height(for width: CGFloat, available: CGFloat) -> CGFloat { button.fittingSize.height }
    override func layout() {
      super.layout()
      // Its words start where the rows' do (6 pt in from its own edge).
      let s = button.fittingSize
      button.frame = CGRect(x: -6, y: 0, width: s.width, height: s.height)
    }
  }

  /// "📎 Crash report sent (size)", "📎 Screen Recording.mov · 48 MB".
  final class AttachmentRow: NSView, DialogContent {
    private let clip = StillLayer()
    private let label: NSTextField
    init(text: String) {
      label = Label(labelWithString: text)
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(clip)
      DewType.track(label, 12)
      label.lineBreakMode = .byTruncatingMiddle
      addSubview(label)
    }

    /// A picture's or recording's line: its name and size.
    static func words(_ file: DewReport.Attachment) -> String {
      "\(file.name) · \(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file))"
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// The paperclip (a layer) to VoiceOver, made once: an image of its own, before the text (and carries the thread's
    /// `report.thread`, handed by the dialog).
    private var clipElement: NSAccessibilityElement?

    override func accessibilityChildren() -> [Any]? {
      var children = AccessibilityFixes.unignored(super.accessibilityChildren() ?? [])
      if !clip.frame.isEmpty,
         let element = AccessibilityFixes.iconElement(.symbol("paperclip"), parent: self, frame: clip.frame, reuse: clipElement, namesUnnamed: true) {
        clipElement = element
        children.insert(element, at: 0)
      }
      return children
    }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat { DewType.height(16) }
    override func layout() {
      super.layout()
      var x: CGFloat = 0
      if let image = SymbolImages.image("paperclip", pointSize: 12, color: .secondaryLabelColor, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: clip)
        clip.frame = CGRect(x: 0, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
        x = image.size.width + 8
      }
      let s = label.intrinsicContentSize
      // The name gives way (cut in its middle) at the row's end.
      label.frame = CGRect(x: x - 2, y: (bounds.height - s.height) / 2, width: min(s.width, max(0, bounds.width - (x - 2))), height: s.height)
    }
  }

  /// The answer field (1 to 4 lines, 8 pt in, on primary at 5 %, r8) and Send, bottoms level.
  /// The message box (primary 5 %, r8): the field, then the paperclip and Send at its end. The field grows with its
  /// lines up to `maxLines`, then scrolls while it's edited; the paperclip and Send stay on its last line.
  final class Answer: NSView, DialogContent {
    private let field: NSTextField
    private let box = NSView()
    var send: ComposerSendButton? { didSet { oldValue?.removeFromSuperview(); if let send { box.addSubview(send) } } }
    /// The paperclip before Send (pictures and recordings for the answer).
    var clip: BasicButton? { didSet { oldValue?.removeFromSuperview(); if let clip { box.addSubview(clip) } } }
    static let maxLines = 6
    private static let iconSide: CGFloat = 28
    /// The icons' room from the box's top and bottom on one line, and Send's from its end, as in the Agents hub.
    private static let iconInset: CGFloat = 11
    private static let endInset: CGFloat = 14
    /// The field's lines at its font (it follows Text size): one line as the field draws it, its cell's padding with it,
    /// and each line after that.
    static func lines(_ font: NSFont?) -> (first: CGFloat, next: CGFloat) {
      let font = font ?? DewType.font(13)
      let cell = NSTextFieldCell(textCell: "Ag")
      cell.font = font
      cell.wraps = true
      return (ceil(cell.cellSize(forBounds: CGRect(x: 0, y: 0, width: 10_000, height: 10_000)).height), NSLayoutManager().defaultLineHeight(for: font))
    }
    private var lines: (first: CGFloat, next: CGFloat) { Self.lines(field.font) }
    /// The room above and below the field in the box: one line is as tall as the icons and `iconInset` each side.
    private var inset: CGFloat { max(6, (Self.iconSide + 2 * Self.iconInset - lines.first) / 2) }
    private var iconsWidth: CGFloat { CGFloat([clip, send].compactMap { $0 }.count) * Self.iconSide }
    init(field: NSTextField) {
      self.field = field
      super.init(frame: .zero)
      box.wantsLayer = true
      box.layer?.cornerRadius = 8
      box.layer?.cornerCurve = .continuous
      addSubview(box)
      field.removeFromSuperview()
      box.addSubview(field)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    private func fieldWidth(_ width: CGFloat) -> CGFloat { max(0, width - 10 - iconsWidth - Self.endInset) }
    private func fieldHeight(_ width: CGFloat) -> CGFloat {
      let w = fieldWidth(width)
      let lines = self.lines
      let size = field.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: w, height: 10_000)) ?? CGSize(width: w, height: lines.first)
      return min(max(lines.first, ceil(size.height)), ceil(lines.first + lines.next * CGFloat(Self.maxLines - 1)))
    }
    func height(for width: CGFloat, available: CGFloat) -> CGFloat { fieldHeight(width) + 2 * inset }
    override func layout() {
      super.layout()
      box.layer?.backgroundColor = NSColor.labelColor.opacity(0.05).cgColor(in: effectiveAppearance)
      box.frame = bounds
      let fh = fieldHeight(bounds.width)
      field.frame = CGRect(x: 8, y: bounds.height - inset - fh, width: fieldWidth(bounds.width), height: fh)
      // On the field's last line, at the box's end: Send last, the paperclip before it. The box isn't flipped: its last line
      // is the field's bottom, at its lowest y.
      let y = field.frame.minY + lines.first / 2 - Self.iconSide / 2
      var x = bounds.width - Self.endInset - Self.iconSide
      for icon in [send, clip].compactMap({ $0 }) {
        icon.frame = CGRect(x: x, y: y, width: Self.iconSide, height: Self.iconSide)
        x -= Self.iconSide
      }
    }
  }

}

/// A report or an answer that didn't go after its card was taken away: its failure toast ("Report not sent", what went
/// wrong) with Try again (design rule K9's action), which opens it again with its words and its pictures and
/// recordings. Their copies are kept (`ReportsStore.keepMedia`) until Try again takes them, the toast goes (dismissed,
/// or timed out), or the account does (`ReportsStore.clear`); a launch removes any a quit left
/// (`DewReportMediaPrep.clearLeft`).
@MainActor
enum ReportRetry {
  private static var watching: [String: StateObservation] = [:]
  /// Each key's toast's center, to take it away (`take` by another way, `forgetAll`).
  private static var toastCenters: [String: ToastCenter] = [:]
  /// What Try again took, by key, for the card it opens to take in turn.
  private static var reopening: [String: (media: [DewReportMedia], answer: String?)] = [:]
  /// An answer's words while its toast shows.
  private static var answers: [String: String] = [:]

  static func offer(env: CommandEnvironment, title: String, message: String?, key: String, media: [DewReportMedia], answer: String? = nil,
                    reopen: @escaping @MainActor () -> Void) {
    guard let app = env.context as? AppState, let store = env.backend?.reports else {
      for folder in Set(media.map { $0.file.deletingLastPathComponent() }) { DewReportMediaPrep.removeFolder(folder) }
      return
    }
    store.keepMedia(media, for: key)
    answers[key] = answer
    let id = "report.retry.\(key)"
    let toasts = app.activeApp.toasts
    toasts.dismiss(id: id)
    toastCenters[key] = toasts
    toasts.post(Toast(id: id, title: title, text: message ?? "", icon: "exclamationmark.triangle.fill", iconColorRole: .failure,
                      showsDismissButton: true, action: Toast.Action(title: "Try again") { [weak store] in
      reopening[key] = (store?.takeKept(key) ?? [], answers.removeValue(forKey: key))
      reopen()
    }))
    // Gone without Try again (its ✕, its time up): what it kept goes.
    watching[id] = StateObservation(value: { toasts.toasts.contains { $0.id == id } }, changed: { [weak store] _ in
      guard !toasts.toasts.contains(where: { $0.id == id }) else { return }
      watching[id] = nil
      toastCenters[key] = nil
      store?.dropKept(key)
      answers[key] = nil
    })
  }

  /// What went wrong, in the person's words (design rule K27): the server's own when it answered, a lost connection's
  /// fix, else `otherwise`, a short line (Try again is the step).
  static func words(_ error: any Error, otherwise: String = "Dew couldn't send it this time.") -> String {
    switch DewAPIError.from(error) {
    case .http(_, let message?) where !message.isEmpty: message
    case .transport: "Dew couldn't connect. Check your internet connection."
    default: otherwise
    }
  }

  /// The answer being written in a thread, parked while a question takes the thread's place (Delete all files): the
  /// thread made again takes it back (`take`).
  static func park(_ key: String, media: [DewReportMedia], answer: String) {
    guard !media.isEmpty || !answer.isEmpty else { return }
    reopening[key] = (media, answer.isEmpty ? nil : answer)
  }

  /// What Try again took (or a question parked) for the card opening under `key`; or, opened another way while its toast
  /// shows, what's kept, and then the toast goes (its Try again would open it empty).
  static func take(_ key: String, store: ReportsStore?) -> (media: [DewReportMedia], answer: String?) {
    if let taken = reopening.removeValue(forKey: key) { return taken }
    let kept = (media: store?.takeKept(key) ?? [], answer: answers.removeValue(forKey: key))
    if !kept.media.isEmpty || kept.answer != nil { dismissToast(key) }
    return kept
  }

  private static func dismissToast(_ key: String) {
    let id = "report.retry.\(key)"
    watching[id] = nil
    toastCenters.removeValue(forKey: key)?.dismiss(id: id)
  }

  /// Signed out (or another account in): nothing of the last account's waits to be sent again: its toasts go, and with
  /// them its words and copies (the store's go in `ReportsStore.clear`).
  static func forgetAll() {
    for key in Array(toastCenters.keys) { dismissToast(key) }
    answers = [:]
    for (media, _) in reopening.values {
      for folder in Set(media.map { $0.file.deletingLastPathComponent() }) { DewReportMediaPrep.removeFolder(folder) }
    }
    reopening = [:]
  }
}
