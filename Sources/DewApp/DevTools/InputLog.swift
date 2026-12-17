import AppKit
import Darwin
import DewCore
import ObjectiveC
import QuartzCore

@_silgen_name("swift_demangle")
private func inputLogDemangle(_ mangled: UnsafePointer<CChar>, _ length: Int, _ output: UnsafeMutablePointer<CChar>?,
                               _ outputSize: UnsafeMutablePointer<Int>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

/// `DEW_COUNTS=1` also writes the app's input log: what set the pointer's shape and what had the keyboard, for
/// two front E2E failures code reading couldn't settle (ui/mini-window "the pointing hand over topbar.titleBar" in the
/// main window; cmd/classic shortcuts "the page got ⌘L and ⌘="). One line per event, into
/// `<--e2e-output>/dew-input.log` (copied back with the run's results), or stderr outside an E2E run: - `cursor
/// set|push|pop <shape>`: every `NSCursor` change, whoever made it (Chromium's own `[cursor set]` too), with the frames
/// that asked (`Image:symbol`), the pointer (screen), the window under it, the view it hits there and that window's
/// cursor-rect state (`rects on|off`, `moving` while a main window's shell motion holds them). - `rects
/// disable|enable|reset|discard|invalidate <view>` on any window, and `rect <shape> <view>` for each cursor rect added
/// that holds the pointer (the cursor rects in force where it is). - `event cursorUpdate|entered|exited <owner>`: the
/// tracking-area events windows deliver; `key <window>` as one becomes key. - `responder <window>: <old> → <new>
/// ok|refused` for each `makeFirstResponder`, with its callers. - `keyDown <keys>` for each key with ⌘ or ⌃, before
/// Dew's monitors route it: the key window, its first responder's chain, `focusedArea`, the displayed and model pages
/// (and whether the displayed page's view is in the window), a pending keyboard focus. - `card main defer|apply <tab>`:
/// the main page card deferring a page to the root's layout, and showing one. - `modal <screen> <id> by <callers>`:
/// each command modal as it's presented (`CommandEnvironment.modalPresented`), with ten frames, so the one that
/// presented it shows (a lone "Got it!" card came up while a new folder's name was being typed; the `responder`
/// line it caused stops five frames short of who presented it). `keyDown ⏎|⎋` too, with the focus, and `modal key
/// <keys> pressed <button> on <card>` when a prompt card's monitor takes one. Off, nothing is swapped. Diagnostic only:
/// remove once both causes are known (`git grep -n InputLog`). Only in a build with the test harness (Debug,
/// ReleaseE2E): a shipped Release build never starts it, `DEW_COUNTS` or not (its view counts are unchanged).
@MainActor
enum InputLog {
  static var isOn: Bool { TestLaunch.isCompiled && ViewCounts.isOn }
  private static var started = false
  nonisolated(unsafe) private static var handle: FileHandle?
  nonisolated(unsafe) private static var lines = 0
  nonisolated private static let cap = 400_000
  nonisolated private static let start = CACurrentMediaTime()
  nonisolated(unsafe) private static var stamp: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "HH:mm:ss.SSS"
    return f
  }()

  static func startIfAsked() {
    guard isOn, !started else { return }
    started = true
    openFile()
    swap(NSCursor.self, "set", #selector(NSCursor.inputLog_set))
    swap(NSCursor.self, "push", #selector(NSCursor.inputLog_push))
    swap(NSCursor.self, "pop", #selector(NSCursor.inputLog_pop))
    swapClass(NSCursor.self, "pop", #selector(NSCursor.inputLog_classPop))
    swap(NSWindow.self, "disableCursorRects", #selector(NSWindow.inputLog_disableCursorRects))
    swap(NSWindow.self, "enableCursorRects", #selector(NSWindow.inputLog_enableCursorRects))
    swap(NSWindow.self, "resetCursorRects", #selector(NSWindow.inputLog_resetCursorRects))
    swap(NSWindow.self, "discardCursorRects", #selector(NSWindow.inputLog_discardCursorRects))
    swap(NSWindow.self, "invalidateCursorRectsForView:", #selector(NSWindow.inputLog_invalidateCursorRects(for:)))
    swap(NSWindow.self, "makeFirstResponder:", #selector(NSWindow.inputLog_makeFirstResponder(_:)))
    swap(NSWindow.self, "becomeKeyWindow", #selector(NSWindow.inputLog_becomeKeyWindow))
    swap(NSWindow.self, "sendEvent:", #selector(NSWindow.inputLog_sendEvent(_:)))
    swap(NSApplication.self, "sendEvent:", #selector(NSApplication.inputLog_sendEvent(_:)))
    swap(NSView.self, "addCursorRect:cursor:", #selector(NSView.inputLog_addCursorRect(_:cursor:)))
    note("start: \(ProcessInfo.processInfo.arguments.dropFirst().joined(separator: " ").prefix(300))")
  }

  /// The main window's command modals as they're presented (`ModalLayer`), once: who presented each.
  private static var watchingModals = false
  static func watchModals(_ env: CommandEnvironment) {
    guard isOn, !watchingModals else { return }
    watchingModals = true
    let previous = env.modalPresented
    env.modalPresented = { modal, modalID in
      note("modal \(modal.screenName) \(modalID.uuidString.prefix(8)) by \(callers(depth: 10))")
      previous?(modal, modalID)
    }
  }

  private static func swap(_ cls: AnyClass, _ original: String, _ replacement: Selector) {
    guard let a = class_getInstanceMethod(cls, NSSelectorFromString(original)), let b = class_getInstanceMethod(cls, replacement) else {
      return note("swap missed: \(cls).\(original)")
    }
    method_exchangeImplementations(a, b)
  }

  private static func swapClass(_ cls: AnyClass, _ original: String, _ replacement: Selector) {
    guard let a = class_getClassMethod(cls, NSSelectorFromString(original)), let b = class_getClassMethod(cls, replacement) else {
      return note("swap missed: +\(cls).\(original)")
    }
    method_exchangeImplementations(a, b)
  }

  private static func openFile() {
    // `--e2e-output=<dir>`, as `LaunchOptions.e2eOutput` reads it (`TestLaunch`).
    guard let output = TestLaunch.value(TestLaunch.Parsed.output) else { return }
    let dir = (output as NSString).expandingTildeInPath
    let path = (dir as NSString).appendingPathComponent("dew-input.log")
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: path, contents: nil)
    handle = FileHandle(forWritingAtPath: path)
  }

  /// One line: ms since launch, the wall clock (UTC, to line it up with results.json's `startedAt`), the text.
  nonisolated static func note(_ text: @autoclosure () -> String) {
    guard Thread.isMainThread, lines < cap else { return }
    lines += 1
    let line = String(format: "%10.1f ", (CACurrentMediaTime() - start) * 1000) + stamp.string(from: Date()) + " " + text() + "\n"
    if let handle { handle.write(Data(line.utf8)) } else { FileHandle.standardError.write(Data(line.utf8)) }
  }

  // MARK: Words

  nonisolated static func name(_ object: AnyObject?) -> String {
    guard let object else { return "nil" }
    let id = (object as? NSView).map { view in MainActor.assumeIsolated { view.accessibilityIdentifier() } } ?? ""
    let short = String(UInt(bitPattern: ObjectIdentifier(object).hashValue) & 0xfffff, radix: 16)
    return "\(type(of: object))@\(short)" + (id.isEmpty ? "" : "[\(id)]")
  }

  nonisolated static func shape(_ cursor: NSCursor?) -> String {
    guard let cursor else { return "nil" }
    guard Thread.isMainThread else { return "?" }
    // On the main thread already (checked above): the cursor isn't sent anywhere, only read there.
    nonisolated(unsafe) let onMain = cursor
    return MainActor.assumeIsolated { shapeOnMain(onMain) }
  }

  private static func shapeOnMain(_ cursor: NSCursor) -> String {
    let known: [(NSCursor, String)] = [(.arrow, "arrow"), (.pointingHand, "hand"), (.iBeam, "iBeam"), (.openHand, "openHand"),
                                       (.closedHand, "closedHand"), (.resizeLeftRight, "resizeLR"), (.resizeUpDown, "resizeUD"),
                                       (.crosshair, "crosshair"), (.operationNotAllowed, "notAllowed")]
    if let match = known.first(where: { $0.0 === cursor }) { return match.1 }
    // Chromium makes its own instances: named by the picture.
    let tiff = cursor.image.tiffRepresentation
    if let match = known.first(where: { $0.0.image.tiffRepresentation == tiff }) { return match.1 + "(copy)" }
    return "custom@" + String(UInt(bitPattern: ObjectIdentifier(cursor).hashValue) & 0xfffff, radix: 16)
  }

  /// Up to `depth` (five) frames that asked, past this file's own: `Image:symbol` (Dew's own demangled).
  nonisolated static func callers(depth: Int = 5) -> String {
    var found: [String] = []
    for number in Thread.callStackReturnAddresses.dropFirst(2) where found.count < depth {
      guard let pointer = UnsafeRawPointer(bitPattern: number.uintValue) else { continue }
      var info = Dl_info()
      guard dladdr(pointer, &info) != 0 else { continue }
      let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
      var symbol = info.dli_sname.map { String(cString: $0) } ?? "?"
      if symbol.contains("inputLog_") || symbol.contains("InputLog") { continue }
      if let demangled = inputLogDemangle(symbol, symbol.utf8.count, nil, nil, 0) {
        symbol = String(cString: demangled)
        free(demangled)
      }
      if symbol.count > 90 { symbol = String(symbol.prefix(90)) + "…" }
      found.append("\(image):\(symbol)")
    }
    return found.joined(separator: " < ")
  }

  /// The pointer (screen), the window under it, the view hit there and its two parents, the window's cursor-rect state.
  nonisolated static func pointer() -> String {
    MainActor.assumeIsolated {
      let mouse = NSEvent.mouseLocation
      let number = NSWindow.windowNumber(at: mouse, belowWindowWithWindowNumber: 0)
      guard let window = NSApp.windows.first(where: { $0.windowNumber == number }) else {
        return String(format: "at (%.0f,%.0f) over other app #%d", mouse.x, mouse.y, number)
      }
      let point = window.convertPoint(fromScreen: mouse)
      var chain: [String] = []
      if let content = window.contentView {
        let root = content.superview ?? content
        var next = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
        while let view = next, chain.count < 3 { chain.append(name(view)); next = view.superview }
      }
      let moving = (window as? MainWindow)?.isShellMoving == true ? ", moving" : ""
      return String(format: "at (%.0f,%.0f) in ", point.x, point.y) + name(window)
        + " hit \(chain.isEmpty ? "none" : chain.joined(separator: " < ")); rects \(window.areCursorRectsEnabled ? "on" : "off")\(moving)"
        + "; key \(name(NSApp.keyWindow))"
    }
  }

  /// The focus as Dew's keys see it, in `window` (`AppState.focusedArea`'s inputs).
  static func focus(in window: NSWindow?) -> String {
    guard let window else { return "no window" }
    var chain: [String] = []
    var next: NSResponder? = window.firstResponder
    while let responder = next, chain.count < 4 { chain.append(name(responder)); next = (responder as? NSView)?.superview }
    var text = "\(name(window)) key \(window.isKeyWindow), first \(chain.joined(separator: " < "))"
    let apps = (NSApp.delegate as? AppDelegate)?.appState?.allWindows ?? []
    if let app = apps.first(where: { $0.window === window }) {
      let displayed = app.displayedPrimaryTab
      let view = displayed.flatMap { app.runtime.browser(for: $0)?.view }
      text += "; focusedArea \(app.focusedArea), displayed \(displayed?.id.uuidString.prefix(8) ?? "nil")"
        + " (view in window \(view?.window === window)), model \(app.mainPaneTab?.id.uuidString.prefix(8) ?? "nil")"
        + (app.pendingKeyboardFocus.map { ", pending \($0.area) for \(String(format: "%.0f", $0.until.timeIntervalSinceNow * 1000)) ms" } ?? "")
        + ", modal \(app.commandSystem?.env.modals.modal.map { "\($0)" }?.prefix(40) ?? "none")"
    }
    return text
  }
}

// `nonisolated`: AppKit can call these off the main thread; `note` drops what isn't on it.
extension NSCursor {
  @objc nonisolated func inputLog_set() {
    InputLog.note("cursor set \(InputLog.shape(self)) by \(InputLog.callers()); \(InputLog.pointer())")
    inputLog_set()
  }

  @objc nonisolated func inputLog_push() {
    InputLog.note("cursor push \(InputLog.shape(self)) by \(InputLog.callers())")
    inputLog_push()
  }

  @objc nonisolated func inputLog_pop() {
    InputLog.note("cursor pop (\(InputLog.shape(self))) by \(InputLog.callers())")
    inputLog_pop()
  }

  @objc nonisolated class func inputLog_classPop() {
    InputLog.note("cursor pop by \(InputLog.callers())")
    inputLog_classPop()
  }
}

extension NSWindow {
  @objc nonisolated func inputLog_disableCursorRects() {
    InputLog.note("rects disable \(InputLog.name(self)) by \(InputLog.callers())")
    inputLog_disableCursorRects()
  }

  @objc nonisolated func inputLog_enableCursorRects() {
    InputLog.note("rects enable \(InputLog.name(self)) by \(InputLog.callers())")
    inputLog_enableCursorRects()
  }

  @objc nonisolated func inputLog_resetCursorRects() {
    InputLog.note("rects reset \(InputLog.name(self)) by \(InputLog.callers())")
    inputLog_resetCursorRects()
  }

  @objc nonisolated func inputLog_discardCursorRects() {
    InputLog.note("rects discard \(InputLog.name(self))")
    inputLog_discardCursorRects()
  }

  @objc nonisolated func inputLog_invalidateCursorRects(for view: NSView) {
    InputLog.note("rects invalidate \(InputLog.name(view)) by \(InputLog.callers())")
    inputLog_invalidateCursorRects(for: view)
  }

  @objc nonisolated func inputLog_makeFirstResponder(_ responder: NSResponder?) -> Bool {
    guard Thread.isMainThread else { return inputLog_makeFirstResponder(responder) }
    let old = MainActor.assumeIsolated { InputLog.name(firstResponder) }
    let ok = inputLog_makeFirstResponder(responder)
    let detached = MainActor.assumeIsolated { (responder as? NSView).map { $0.window == nil } ?? false }
    InputLog.note("responder \(InputLog.name(self)): \(old) → \(InputLog.name(responder)) "
                      + "\(ok ? "ok" : "refused")\(detached ? " (no window)" : "") by \(InputLog.callers())")
    return ok
  }

  @objc nonisolated func inputLog_becomeKeyWindow() {
    InputLog.note("key \(InputLog.name(self))")
    inputLog_becomeKeyWindow()
  }

  @objc nonisolated func inputLog_sendEvent(_ event: NSEvent) {
    switch event.type {
    case .cursorUpdate, .mouseEntered, .mouseExited:
      let kind = event.type == .cursorUpdate ? "cursorUpdate" : event.type == .mouseEntered ? "entered" : "exited"
      let owner = event.trackingArea.map { InputLog.name($0.owner as AnyObject?) } ?? "cursor rect"
      InputLog.note("event \(kind) \(owner) in \(InputLog.name(self))")
    default: break
    }
    inputLog_sendEvent(event)
  }
}

extension NSApplication {
  /// Before Dew's own routing (`DewApplication.sendEvent`'s super, where the key monitors run).
  @objc nonisolated func inputLog_sendEvent(_ event: NSEvent) {
    // ⏎ and ⎋ alone too: a modal's buttons take them.
    if Thread.isMainThread, event.type == .keyDown,
       !event.modifierFlags.intersection([.command, .control]).isEmpty || [36, 76, 53].contains(event.keyCode) {
      let keys = event.modifierFlags.intersection([.command, .control, .option, .shift]).description(of: event)
      // On the main thread (checked above): the window is only read there.
      nonisolated(unsafe) let window = event.window
      InputLog.note("keyDown \(keys): \(MainActor.assumeIsolated { InputLog.focus(in: window) })")
    }
    inputLog_sendEvent(event)
  }
}

private extension NSEvent.ModifierFlags {
  nonisolated func description(of event: NSEvent) -> String {
    var text = ""
    if contains(.control) { text += "⌃" }
    if contains(.option) { text += "⌥" }
    if contains(.shift) { text += "⇧" }
    if contains(.command) { text += "⌘" }
    switch event.keyCode {
    case 36, 76: return text + "⏎"
    case 53: return text + "⎋"
    default: return text + (event.charactersIgnoringModifiers ?? "?")
    }
  }
}

extension NSView {
  @objc nonisolated func inputLog_addCursorRect(_ rect: NSRect, cursor: NSCursor) {
    inputLog_addCursorRect(rect, cursor: cursor)
    guard Thread.isMainThread else { return }
    let holds = MainActor.assumeIsolated { () -> Bool in
      guard let window else { return false }
      let mouse = window.mouseLocationOutsideOfEventStream
      return convert(rect, to: nil).contains(mouse)
    }
    if holds { InputLog.note("rect \(InputLog.shape(cursor)) \(InputLog.name(self)) holds the pointer") }
  }
}
