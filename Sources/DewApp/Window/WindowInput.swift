import AppKit
import Carbon.HIToolbox
import DewCore

/// Synthetic input that goes through the real AppKit paths, shared by `dew ui` and the E2E tests (`E2EInput`, which
/// adds the tests' own gestures).
///
/// Default delivery is `NSApp.postEvent(_:atStart:)`: events enter the app's event queue, so local NSEvent monitors
/// (shortcut pipeline, sidebar drag engine), tracking loops (`nextEvent(matching:)`) and `-[NSApplication sendEvent:]`
/// (→ the views / Chromium) all see them. `.send` dispatches directly with `NSApp.sendEvent` (kept for comparison /
/// special cases); a local monitor saw those too on a test Mac (2026-11-05): `isSending` tells them from the
/// person's.
///
/// Caveat for product code: `NSEvent.mouseLocation`, `NSEvent.pressedMouseButtons` and the
/// class-level `NSEvent.modifierFlags` reflect the hardware and do not change for synthetic events — drag/hover engines
/// must use the event's own `locationInWindow` / type / flags instead, or E2E results are meaningless. In background
/// test runs (`--e2e-background`) they answer for the test's own posted input instead (`E2EVirtualPointer`).
@MainActor
enum WindowInput {
  enum Delivery: String, Sendable { case post, send }
  enum Button: Sendable {
    case left, right, middle
    /// A mouse's side buttons: AppKit's button numbers 3 and 4.
    case back, forward
  }

  static var delivery: Delivery = .post
  /// Told about each event before it's delivered (the E2E runner keeps a log of them).
  static var onDispatch: (@MainActor (NSEvent) -> Void)?

  /// Events `dew ui` posts, by time (`postingForDew`, or posted while a command delivers, `AgentInput.inCommand`): not
  /// the person's (`AgentTakeoverWatch`, `AgentInput`). Sent ones (`.send`) are handled inside the command already.
  private static var ownTimes: [TimeInterval] = []
  private static var postingForDew = false

  /// Posts `body`'s events as Dew's own.
  static func asDew<T>(_ body: () throws -> T) rethrows -> T {
    postingForDew = true
    defer { postingForDew = false }
    return try body()
  }

  static func isOwn(_ event: NSEvent) -> Bool { ownTimes.contains { abs($0 - event.timestamp) < 0.000_001 } }

  /// Events a command sent straight to a window or the app (`.send`), by time: handled inside the command, but Chromium
  /// can hand a key back through `-[NSApplication sendEvent:]` later, and that one is the agent's too (`isAgents`). Apart
  /// from `ownTimes`, which the takeover watch reads.
  private static var sentTimes: [TimeInterval] = []

  /// A command sent `event` itself.
  static func noteSentByAgent(_ event: NSEvent) {
    if AgentInput.inCommand { sentTimes = sentTimes.suffix(31) + [event.timestamp] }
  }

  /// An agent's: posted or sent by a `dew` command (`DewApplication.sendEvent`, `AgentInput`).
  static func isAgents(_ event: NSEvent) -> Bool { isOwn(event) || sentTimes.contains { abs($0 - event.timestamp) < 0.000_001 } }

  /// Mouse-ups a command posted that the app hasn't handled yet: a control acts on its mouse-up, so the command waits for
  /// them before it answers (`DewCommands.asAgentInput`), and a switch it pressed can say it refused.
  private(set) static var ownMouseUpsQueued = 0
  /// The app saw one of them (`LinkClickModifiers`).
  static func ownMouseUpHandled() { ownMouseUpsQueued = max(0, ownMouseUpsQueued - 1) }
  /// A command starts counting afresh: one an earlier command posted that never arrived doesn't hold it up.
  static func forgetQueuedMouseUps() { ownMouseUpsQueued = 0 }

  static func dispatch(_ event: NSEvent, via: Delivery? = nil) {
    if postingForDew || (AgentInput.inCommand && (via ?? delivery) == .post) {
      ownTimes = ownTimes.suffix(31) + [event.timestamp]
      if event.type == .leftMouseUp, (via ?? delivery) == .post { ownMouseUpsQueued += 1 }
    } else {
      noteSentByAgent(event)
    }
    if event.type == .flagsChanged {
      modifiersDown = event.modifierFlags.intersection(modifierMask)
      modifiersWindow = event.windowNumber
    }
    onDispatch?(event)
#if DEW_E2E
    Harness.hooks?.trackPointer(event)
#endif
    switch via ?? delivery {
    case .post: NSApp.postEvent(event, atStart: false)
    case .send:
      sending += 1
      defer { sending -= 1 }
      NSApp.sendEvent(event)
    }
  }

  /// Whether the event being handled now is one `dispatch` is sending (`.send`), not the person's: a local monitor sees
  /// those as well (`BackgroundMenuGuard`, 2026-11-05).
  static var isSending: Bool { sending > 0 }
  private static var sending = 0

  static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  static let modifierMask: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
  /// The modifiers the last flagsChanged this sent left down: a test that failed between a ⌘ down and its ⌘ up leaves
  /// them here, and the app's own monitors (Magic Preview, the ⌘-hold badges) think ⌘ is still held. The E2E runner
  /// lets them go after every test (`E2EHeldModifiers`).
  static private(set) var modifiersDown: NSEvent.ModifierFlags = []
  private static var modifiersWindow = 0

  /// Lets go of `modifiersDown` (one flagsChanged per key, as hardware), in the window they went down in or `fallback`.
  /// Returns what was down.
  @discardableResult
  static func releaseModifiersDown(fallback: NSWindow? = nil) -> NSEvent.ModifierFlags {
    let down = modifiersDown
    guard !down.isEmpty else { return [] }
    var current = down
    let number = NSApp.window(withWindowNumber: modifiersWindow)?.windowNumber ?? fallback?.windowNumber ?? 0
    for (flag, code) in modifierKeyCodes.reversed() where down.contains(flag) {
      current.remove(flag)
      if let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: current, timestamp: now, windowNumber: number,
                                  context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) {
        dispatch(e)
      }
    }
    modifiersDown = []
    return down
  }

  /// Hardware mouse events carry increasing event numbers; code de-duplicating on `eventNumber` (e.g. a drag engine
  /// ignoring a repeated mouse-up) would otherwise see every synthetic event as the same one.
  private static var eventCounter = Int(Int32.max / 2) + Int.random(in: 0..<100_000)
  static func nextEventNumber() -> Int { eventCounter += 1; return eventCounter }

  /// Lets the run loop drain posted events (a posted event is handled on the next run-loop pass).
  static func settle(_ seconds: TimeInterval = 0.016) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
  }

  // MARK: Mouse

  static func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow, modifiers: NSEvent.ModifierFlags = [],
                         clickCount: Int = 1, pressure: Float = 1) -> NSEvent? {
    NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: now, windowNumber: window.windowNumber,
                       context: nil, eventNumber: nextEventNumber(), clickCount: clickCount, pressure: pressure)
  }

  static func move(to point: NSPoint, in window: NSWindow, modifiers: NSEvent.ModifierFlags = [], via: Delivery? = nil) async {
    if let e = mouseEvent(.mouseMoved, at: point, in: window, modifiers: modifiers, clickCount: 0, pressure: 0) { dispatch(e, via: via) }
    await settle()
  }

  /// Posts flagsChanged for each modifier going down (true) or up, like hardware does around a modified click.
  static func modifierTransitions(_ modifiers: NSEvent.ModifierFlags, down: Bool, in window: NSWindow, via: Delivery? = nil) {
    let mods = modifiers.intersection([.command, .shift, .option, .control])
    guard !mods.isEmpty else { return }
    var current: NSEvent.ModifierFlags = down ? [] : mods
    let order = down ? modifierKeyCodes : modifierKeyCodes.reversed()
    for (flag, code) in order where mods.contains(flag) {
      if down { current.insert(flag) } else { current.remove(flag) }
      if let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: current, timestamp: now, windowNumber: window.windowNumber,
                                  context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) {
        dispatch(e, via: via)
      }
    }
  }

  static func click(at point: NSPoint, in window: NSWindow, button: Button = .left, modifiers: NSEvent.ModifierFlags = [],
                    clickCount: Int = 1, holdFor: TimeInterval = 0.05, via: Delivery? = nil) async {
    modifierTransitions(modifiers, down: true, in: window, via: via)
    defer { modifierTransitions(modifiers, down: false, in: window, via: via) }
    await move(to: point, in: window, modifiers: modifiers, via: via)
    for n in 1...max(1, clickCount) {
      switch button {
      case .left, .right:
        let (down, up): (NSEvent.EventType, NSEvent.EventType) = button == .left ? (.leftMouseDown, .leftMouseUp) : (.rightMouseDown, .rightMouseUp)
        if let e = mouseEvent(down, at: point, in: window, modifiers: modifiers, clickCount: n) { dispatch(e, via: via) }
        await settle(holdFor)
        if let e = mouseEvent(up, at: point, in: window, modifiers: modifiers, clickCount: n, pressure: 0) { dispatch(e, via: via) }
      case .middle, .back, .forward:
        // NSEvent(cgEvent:) of a fresh Quartz event loses the window; round-trip an AppKit event instead and set the
        // button number (2 middle, 3 back, 4 forward) on its CGEvent, which keeps windowNumber + locationInWindow.
        let number: Int64 = button == .middle ? 2 : button == .back ? 3 : 4
        for type in [NSEvent.EventType.otherMouseDown, .otherMouseUp] {
          guard let base = mouseEvent(type, at: point, in: window, modifiers: modifiers, clickCount: n, pressure: type == .otherMouseDown ? 1 : 0),
                let cg = base.cgEvent else { continue }
          cg.setIntegerValueField(.mouseEventButtonNumber, value: number)
          if let e = NSEvent(cgEvent: cg) { dispatch(e, via: via) }
          await settle(type == .otherMouseDown ? holdFor : 0.016)
        }
      }
      await settle(0.03)
    }
    await settle(0.03)
  }

  /// A navigation swipe (`NSEvent` type `.swipe`) at a window point: what a three-finger trackpad swipe set to swipe
  /// between pages sends, and Logi Options+ for a mouse's Back and Forward. A gesture event (Quartz type 29) of HID
  /// type swipe (field 110: 16) with its direction (field 115: 4 left, 8 right), which AppKit turns into `.swipe` with
  /// `deltaX` +1 (`back`) or -1, as it does the window server's; retyped from an AppKit mouse event's, which keeps
  /// windowNumber + locationInWindow.
  static func swipe(back: Bool, at point: NSPoint, in window: NSWindow, via: Delivery? = nil) {
    guard let base = mouseEvent(.mouseMoved, at: point, in: window, clickCount: 0, pressure: 0), let cg = base.cgEvent,
          let gesture = CGEventType(rawValue: 29), let hidType = CGEventField(rawValue: 110),
          let direction = CGEventField(rawValue: 115) else { return }
    cg.type = gesture
    cg.setIntegerValueField(hidType, value: 16)
    cg.setIntegerValueField(direction, value: back ? 4 : 8)
    if let e = NSEvent(cgEvent: cg), e.type == .swipe { dispatch(e, via: via) }
  }

  /// Scroll-wheel event at a window point. Built by retyping an AppKit mouse event's CGEvent (keeps windowNumber and
  /// locationInWindow; a fresh Quartz scroll event would be window-less and dropped). `precise` = trackpad-style pixels.
  /// `momentum`: Quartz momentum phase (1 begin, 2 continue, 3 end), as after a trackpad fling.
  static func scroll(dx: CGFloat = 0, dy: CGFloat, at point: NSPoint, in window: NSWindow, precise: Bool = true,
                     phase: NSEvent.Phase = [], momentum: Int64? = nil, via: Delivery? = nil) {
    guard let base = mouseEvent(.mouseMoved, at: point, in: window, clickCount: 0, pressure: 0), let cg = base.cgEvent else { return }
    cg.type = .scrollWheel
    let lines = { (v: CGFloat) -> Int64 in Int64((v / 10).rounded(.towardZero)) }
    cg.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: precise ? lines(dy) : Int64(dy.rounded()))
    cg.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: precise ? lines(dx) : Int64(dx.rounded()))
    cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy.rounded()))
    cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx.rounded()))
    cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
    cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
    if !phase.isEmpty { cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue)) }
    if let momentum { cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum) }
    if let e = NSEvent(cgEvent: cg) { dispatch(e, via: via) }
  }

  // MARK: Keyboard

  struct Key: Sendable, Equatable {
    var keyCode: UInt16
    var characters: String
    var charactersIgnoringModifiers: String
    var impliedModifiers: NSEvent.ModifierFlags = []

    static let returnKey = Key(keyCode: UInt16(kVK_Return), characters: "\r", charactersIgnoringModifiers: "\r")
    static let tab = Key(keyCode: UInt16(kVK_Tab), characters: "\t", charactersIgnoringModifiers: "\t")
    static let space = Key(keyCode: UInt16(kVK_Space), characters: " ", charactersIgnoringModifiers: " ")
    static let delete = Key(keyCode: UInt16(kVK_Delete), characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}")
    static let forwardDelete = fn(UInt16(kVK_ForwardDelete), NSDeleteFunctionKey)
    static let escape = Key(keyCode: UInt16(kVK_Escape), characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}")
    static let upArrow = arrow(UInt16(kVK_UpArrow), NSUpArrowFunctionKey)
    static let downArrow = arrow(UInt16(kVK_DownArrow), NSDownArrowFunctionKey)
    static let leftArrow = arrow(UInt16(kVK_LeftArrow), NSLeftArrowFunctionKey)
    static let rightArrow = arrow(UInt16(kVK_RightArrow), NSRightArrowFunctionKey)
    static let home = fn(UInt16(kVK_Home), NSHomeFunctionKey)
    static let end = fn(UInt16(kVK_End), NSEndFunctionKey)
    static let pageUp = fn(UInt16(kVK_PageUp), NSPageUpFunctionKey)
    static let pageDown = fn(UInt16(kVK_PageDown), NSPageDownFunctionKey)

    private static func fn(_ code: UInt16, _ scalar: Int) -> Key {
      let s = String(Character(UnicodeScalar(UInt32(scalar))!))
      return Key(keyCode: code, characters: s, charactersIgnoringModifiers: s, impliedModifiers: [.function])
    }
    private static func arrow(_ code: UInt16, _ scalar: Int) -> Key {
      var k = fn(code, scalar); k.impliedModifiers = [.function, .numericPad]; return k
    }

    /// US-ANSI mapping for printable characters (uppercase / shifted symbols imply ⇧).
    static func character(_ c: Character) -> Key? {
      let s = String(c)
      if let code = usBase[s] { return Key(keyCode: code, characters: s, charactersIgnoringModifiers: s) }
      if let base = usShifted[s], let code = usBase[base] {
        return Key(keyCode: code, characters: s, charactersIgnoringModifiers: s, impliedModifiers: [.shift])
      }
      let lower = s.lowercased()
      if lower != s, let code = usBase[lower] {
        return Key(keyCode: code, characters: s, charactersIgnoringModifiers: s, impliedModifiers: [.shift])
      }
      return nil
    }

    static let usBase: [String: UInt16] = [
      "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
      "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
      "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
      "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49, "`": 50,
    ]
    static let usShifted: [String: String] = [
      "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", "_": "-", "+": "=",
      "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]
  }

  static let modifierKeyCodes: [(NSEvent.ModifierFlags, UInt16)] = [
    (.command, UInt16(kVK_Command)), (.shift, UInt16(kVK_Shift)), (.option, UInt16(kVK_Option)), (.control, UInt16(kVK_Control)),
  ]

  static func keyEvent(_ type: NSEvent.EventType, key: Key, modifiers: NSEvent.ModifierFlags, in window: NSWindow, isRepeat: Bool = false) -> NSEvent? {
    let flags = modifiers.union(key.impliedModifiers)
    // With ⌘/⌃ the "characters" of a letter stay the base letter (AppKit behavior for shortcuts).
    var chars = key.characters
    var ignoring = key.charactersIgnoringModifiers
    if flags.contains(.shift), key.characters.count == 1, let c = key.characters.first, c.isLetter {
      chars = c.uppercased(); ignoring = c.uppercased()
    }
    if flags.contains(.control), let c = chars.unicodeScalars.first, c.isASCII, CharacterSet.letters.contains(c) {
      chars = String(UnicodeScalar(UInt8(c.value & 0x1f)))   // ⌃a → U+0001
    }
    return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: now, windowNumber: window.windowNumber,
                            context: nil, characters: chars, charactersIgnoringModifiers: ignoring, isARepeat: isRepeat,
                            keyCode: key.keyCode)
  }

  static func flagsChanged(_ flags: NSEvent.ModifierFlags, keyCode: UInt16, in window: NSWindow) -> NSEvent? {
    NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: now, windowNumber: window.windowNumber,
                     context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode)
  }

  /// Press and release one key. Modifier keys get their own flagsChanged events (like real hardware).
  static func press(_ key: Key, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow, hold: TimeInterval = 0.03,
                    via: Delivery? = nil) async {
    let mods = modifiers.intersection([.command, .shift, .option, .control])
    var current: NSEvent.ModifierFlags = []
    var keyIsDown = false
    // Any way out lets go of what went down: the key, then the modifiers. Today nothing here throws and a canceled
    // `settle` returns at once, so the normal path does it; this keeps it so if a step here ever throws or returns early.
    defer {
      if keyIsDown, let e = keyEvent(.keyUp, key: key, modifiers: modifiers, in: window) { dispatch(e, via: via) }
      for (flag, code) in modifierKeyCodes.reversed() where current.contains(flag) {
        current.remove(flag)
        if let e = flagsChanged(current, keyCode: code, in: window) { dispatch(e, via: via) }
      }
    }
    for (flag, code) in modifierKeyCodes where mods.contains(flag) {
      current.insert(flag)
      if let e = flagsChanged(current, keyCode: code, in: window) { dispatch(e, via: via) }
    }
    if let e = keyEvent(.keyDown, key: key, modifiers: modifiers, in: window) { dispatch(e, via: via); keyIsDown = true }
    await settle(hold)
    if let e = keyEvent(.keyUp, key: key, modifiers: modifiers, in: window) { dispatch(e, via: via) }
    keyIsDown = false
    for (flag, code) in modifierKeyCodes.reversed() where mods.contains(flag) {
      current.remove(flag)
      if let e = flagsChanged(current, keyCode: code, in: window) { dispatch(e, via: via) }
    }
    await settle(0.02)
  }
}
