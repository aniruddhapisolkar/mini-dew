import AppKit
import DewCore

/// A developer mode window (`DeveloperTools`): a standard macOS window with the system's own table, text and buttons,
/// like an inspector. QA's tool, not a Dew surface: it keeps the system's look (design rule G1: the system's own for a
/// system surface), so no Dew glass or card.
@MainActor
final class DeveloperWindow: NSObject, NSWindowDelegate {
  let window: NSWindow
  var onClose: (() -> Void)?
  private var reloadContent: () -> Void = {}
  private var keep: [AnyObject] = []

  private init(title: String, size: NSSize) {
    window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                      backing: .buffered, defer: false)
    super.init()
    window.title = title
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 420, height: 260)
    window.delegate = self
    window.center()
  }

  var isVisible: Bool { window.isVisible }

  func bringForward() { window.makeKeyAndOrderFront(nil) }

  func reload() { reloadContent() }

  func close() { window.close() }

  func windowWillClose(_ notification: Notification) { onClose?() }

  // MARK: Pieces

  private static func button(_ title: String, _ action: @escaping () -> Void) -> NSButton {
    let target = ClosureTarget(action)
    let b = NSButton(title: title, target: target, action: #selector(ClosureTarget.run))
    b.bezelStyle = .push
    objc_setAssociatedObject(b, &ClosureTarget.key, target, .OBJC_ASSOCIATION_RETAIN)
    return b
  }

  private static func textView() -> (NSScrollView, NSTextView) {
    let scroll = NSTextView.scrollableTextView()
    let text = scroll.documentView as! NSTextView
    text.isEditable = false
    text.isSelectable = true
    text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)  // text-size: QA's developer window, a dev-only tool (keeps the system's look)
    text.textContainerInset = NSSize(width: 8, height: 8)
    scroll.hasVerticalScroller = true
    return (scroll, text)
  }

  private static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  /// Content and a row of buttons under it, trailing.
  private func layOut(_ content: NSView, buttons: [NSView], status: NSTextField? = nil) {
    let row = NSStackView(views: (status.map { [$0] } ?? []) + [NSView()] + buttons)
    row.orientation = .horizontal
    row.spacing = 8
    let stack = NSStackView(views: [content, row])
    stack.orientation = .vertical
    stack.spacing = 12
    stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    stack.alignment = .leading
    content.translatesAutoresizingMaskIntoConstraints = false
    row.translatesAutoresizingMaskIntoConstraints = false
    let container = NSView()
    stack.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: container.leadingAnchor), stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      stack.topAnchor.constraint(equalTo: container.topAnchor), stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      content.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24), row.widthAnchor.constraint(equalTo: content.widthAnchor),
    ])
    content.setContentHuggingPriority(.defaultLow, for: .vertical)
    window.contentView = container
  }

  // MARK: Extensions

  static func extensions(load: @escaping () async -> DeveloperExtensionReport.Report?, pages: @escaping () -> [DeveloperExtensionReport.Page],
                         openDevTools: @escaping (DeveloperExtensionReport.Extension) -> Void) -> DeveloperWindow {
    let w = DeveloperWindow(title: "Extension diagnostics", size: NSSize(width: 900, height: 620))
    let list = ExtensionTable()
    let listScroll = NSScrollView()
    listScroll.documentView = list.table
    listScroll.hasVerticalScroller = true
    let (detailScroll, detail) = textView()
    // The list at a fixed width, the picked extension's detail filling the rest.
    let split = NSStackView(views: [listScroll, detailScroll])
    split.orientation = .horizontal
    split.spacing = 12
    split.distribution = .fill
    listScroll.translatesAutoresizingMaskIntoConstraints = false
    detailScroll.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      listScroll.widthAnchor.constraint(equalToConstant: 300),
      detailScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
      listScroll.heightAnchor.constraint(equalTo: split.heightAnchor),
      detailScroll.heightAnchor.constraint(equalTo: split.heightAnchor),
    ])
    detailScroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let status = NSTextField(labelWithString: "Reading…")
    status.textColor = .secondaryLabelColor
    var report: DeveloperExtensionReport.Report?
    func showDetail() {
      guard let e = list.picked else { detail.string = report == nil ? "" : "Pick an extension."; return }
      detail.string = describe(e, pages: pages())
    }
    list.onPick = { _ in showDetail() }
    w.reloadContent = {
      Task { @MainActor in
        report = await load()
        list.set(report?.extensions ?? [])
        status.stringValue = report.map { "\($0.extensions.count) extension\($0.extensions.count == 1 ? "" : "s")" }
          ?? "The engine's extension page didn't answer."
        showDetail()
      }
    }
    w.layOut(split, buttons: [
      button("Refresh") { w.reload() },
      button("Open DevTools") { if let e = list.picked { openDevTools(e) } },
      button("Copy") { copy(detail.string) },
    ], status: status)
    w.keep = [list]
    w.reload()
    return w
  }

  /// One extension's detail: its state, its worker, the errors Chromium keeps (errors first), the pages it can name and read.
  static func describe(_ e: DeveloperExtensionReport.Extension, pages: [DeveloperExtensionReport.Page]) -> String {
    var lines = ["\(e.name) \(e.version)", "id \(e.id), \(e.state.lowercased()), \(e.location.lowercased().replacingOccurrences(of: "_", with: " "))"]
    let worker: String
    if let w = e.worker { worker = w.running ? "running (process \(w.renderProcessID))" : "stopped" } else { worker = e.hasWorker ? "stopped" : "none" }
    lines.append("Service worker: \(worker)")
    lines.append("Sites: \(e.hasAllHosts ? "all" : e.hosts.isEmpty ? "on click or none" : e.hosts.joined(separator: ", "))\(e.incognito ? ", allowed in private pages" : "")")
    lines.append("")
    // Chromium keeps an extension's errors only where its error collection is on (an unpacked one; others when turned on
    // in Chrome's own page): read as it is, never changed.
    lines.append("Errors and warnings (\(e.problems.count))\(e.errorCollection ? "" : ", not kept by Chromium for this extension")")
    if e.problems.isEmpty { lines.append("  none") }
    if e.privateErrors > 0 { lines.append("  \(e.privateErrors) in private pages, not shown") }
    for p in e.problems {
      lines.append("  \(p.isError ? "error" : "warning")\(p.fromWorker ? " (worker)" : ""): \(p.message)\(p.occurrences > 1 ? " x\(p.occurrences)" : "")")
      if !p.source.isEmpty { lines.append("    \(p.source)") }
      for frame in p.stack { lines.append("    at \(frame)") }
    }
    lines.append("")
    lines.append("Pages it can see")
    let seen = pages.compactMap { p -> String? in
      let s = DeveloperExtensionReport.sees(p, e)
      guard s.tab, let id = p.tabID else { return nil }
      // A private page is never named (Dew keeps nothing of private browsing).
      return "  tab \(id) " + (p.isPrivate ? "a private page" : s.address ? p.host : "(address hidden)")
    }
    lines += seen.isEmpty ? ["  none"] : seen
    return lines.joined(separator: "\n")
  }
}

/// A button's action as a closure.
private final class ClosureTarget: NSObject {
  nonisolated(unsafe) static var key = 0
  let action: () -> Void
  init(_ action: @escaping () -> Void) { self.action = action }
  @objc func run() { action() }
}

/// The extension list.
@MainActor
private final class ExtensionTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  let table = NSTableView()
  private var rows: [DeveloperExtensionReport.Extension] = []
  private var pickedID: String?
  var onPick: (DeveloperExtensionReport.Extension?) -> Void = { _ in }
  var picked: DeveloperExtensionReport.Extension? { table.selectedRow >= 0 && table.selectedRow < rows.count ? rows[table.selectedRow] : nil }

  override init() {
    super.init()
    for (id, title, width) in [("name", "Extension", 150.0), ("worker", "Worker", 64.0), ("errors", "Errors", 56.0)] {
      let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
      column.title = title
      column.width = width
      table.addTableColumn(column)
    }
    table.style = .fullWidth
    table.dataSource = self
    table.delegate = self
  }

  func set(_ extensions: [DeveloperExtensionReport.Extension]) {
    rows = extensions
    table.reloadData()
    let i = pickedID.flatMap { id in rows.firstIndex { $0.id == id } } ?? (rows.isEmpty ? nil : 0)
    if let i { table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false) }
  }

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard let id = tableColumn?.identifier.rawValue, rows.indices.contains(row) else { return nil }
    let e = rows[row]
    let errors = e.problems.filter(\.isError).count
    let text: String
    switch id {
    case "name": text = e.name
    case "worker": text = e.worker?.running == true ? "running" : (e.hasWorker ? "stopped" : "none")
    default: text = errors == 0 ? "" : String(errors)
    }
    let cell = NSTextField(labelWithString: text)
    cell.lineBreakMode = .byTruncatingTail
    cell.textColor = id == "errors" && errors > 0 ? .systemRed : (e.state == "ENABLED" ? .labelColor : .secondaryLabelColor)
    return cell
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    pickedID = picked?.id
    onPick(picked)
  }
}
