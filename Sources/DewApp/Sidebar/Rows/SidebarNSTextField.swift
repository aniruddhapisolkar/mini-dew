import AppKit
import DewCore

/// A row's rename field: its font is a recipe at the person's Text size (`DewType`), kept whatever is set on it.
final class SidebarNSTextField: NSTextField {
  private let fieldSize: CGFloat
  private let fieldWeight: NSFont.Weight
  private let autoFocus: Bool
  var accent: NSColor
  var focusOnDemand = false
  var endsOnClickAway = false
  /// autoFocus puts the caret after the words instead of selecting them (a name being typed, shown again).
  var focusesAtEnd = false
  private weak var lastWindow: NSWindow?
  private var clickAwayMonitor: Any?

  init(fieldSize: CGFloat, weight: NSFont.Weight = .regular, autoFocus: Bool, accent: NSColor) {
    self.fieldSize = fieldSize
    fieldWeight = weight
    self.autoFocus = autoFocus
    self.accent = accent
    super.init(frame: .zero)
    DewType.track(self, fieldSize, weight: weight)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var font: NSFont? {
    get { super.font }
    set { super.font = DewType.font(fieldSize, weight: fieldWeight) }
  }

  override var acceptsFirstResponder: Bool {
    guard focusOnDemand else { return super.acceptsFirstResponder }
    guard let event = NSApp.currentEvent, event.window === window, [.leftMouseDown, .keyDown].contains(event.type) else { return false }
    return super.acceptsFirstResponder
  }

  override func becomeFirstResponder() -> Bool {
    let result = super.becomeFirstResponder()
    configureEditor()
    if result && endsOnClickAway { watchClicksAway() }
    return result
  }

  override func textDidEndEditing(_ notification: Notification) {
    stopWatchingClicks()
    super.textDidEndEditing(notification)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil { stopWatchingClicks() }
    super.viewWillMove(toWindow: newWindow)
  }

  /// While editing, a mouse-down outside the field (another row, a button, the page, another window) ends editing
  /// first; the click itself goes on as usual.
  private func watchClicksAway() {
    guard clickAwayMonitor == nil else { return }
    // Pointer action: none — a click outside ends a rename
    clickAwayMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated {
        guard let self, let window = self.window, self.currentEditor() != nil else { self?.stopWatchingClicks(); return }
        let inside = e.window === window && self.bounds.contains(self.convert(e.locationInWindow, from: nil))
        if !inside { window.makeFirstResponder(nil) }
      }
      return event
    }
  }

  private func stopWatchingClicks() {
    if let monitor = clickAwayMonitor { NSEvent.removeMonitor(monitor) }
    clickAwayMonitor = nil
  }

  func configureEditor() {
    if let editor = currentEditor() as? NSTextView {
      // AppKit reuses the window's field editor. Its background must stay transparent too, including when focus
      // arrives by clicking rather than by the rename command; otherwise it paints a dark rectangle over the row.
      editor.drawsBackground = false
      editor.backgroundColor = .clear
      editor.insertionPointColor = accent
      editor.selectedTextAttributes[.backgroundColor] = accent.withAlphaComponent(0.3)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window !== lastWindow else { return }
    lastWindow = window
    guard autoFocus, window != nil else { return }
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let window = self.window else { return }
        window.makeFirstResponder(self)
        let length = (self.stringValue as NSString).length
        self.currentEditor()?.selectedRange = self.focusesAtEnd ? NSRange(location: length, length: 0) : NSRange(location: 0, length: length)
      }
    }
  }
}
