import AppKit
import Observation

/// Whether a Dew panel that can take the Mac's keyboard takes it as it shows. A popover (`DewPopover`), Quick Search
/// (`QuickSearchPanel`) and the folder peek are non-activating panels:
/// made key while Dew isn't the app in front, AppKit hands them the Mac's keyboard without bringing Dew forward
/// (`-[NSWindow becomeKeyWindow]` → `-[NSApplication _stealKeyFocusWithOptions:]`, read on macOS 26 and 27). The person
/// keeps seeing their other app, and their typing goes into Dew. So one of these takes the keyboard only when:
/// 1. Dew is the app in front for macOS (`dewInFront`, LaunchServices' answer). Not `NSApp.isActive`, which already
///    reads true while a panel holds the keyboard over another app;
/// 2. the window it opens from has the keyboard already (a popover from Quick Search while it's typed in);
/// 3. the event that opened it is the person's own click or key in Dew, not an agent's (`isAgentsEvent`), in the moment
///    before macOS reports Dew in front;
/// 4. the caller says the person asked for it over another app: ⌥⌘N and the menu-bar Agents icon.
/// Otherwise an agent's input (`AgentInput.isActive`) is refused: nothing opens, and its command fails with
/// `refusalExitCode`; anything else shows without the keyboard. Offers that open by themselves (the translator, "New
/// extension!") don't get this far: they wait until Dew is in front (`isFront`, `PendingOffer`).
@MainActor
public enum PanelKeyboard {
  public enum Decision: Equatable, Sendable {
    /// Made key: it takes the keyboard.
    case take
    /// Shown, without the keyboard.
    case showWithout
    /// Not shown: an agent opened it while Dew is behind (`refuse`).
    case refuse
  }

  public struct Inputs: Equatable, Sendable {
    public var dewInFront: Bool
    public var openerHasKeyboard: Bool
    public var personInput: Bool
    public var personAsked: Bool
    public var agentInput: Bool

    public init(dewInFront: Bool, openerHasKeyboard: Bool = false, personInput: Bool = false, personAsked: Bool = false,
                agentInput: Bool = false) {
      self.dewInFront = dewInFront
      self.openerHasKeyboard = openerHasKeyboard
      self.personInput = personInput
      self.personAsked = personAsked
      self.agentInput = agentInput
    }
  }

  /// The rule (above). An agent's input outranks an event that only looks like the person's: while a command delivers,
  /// the last event is often the person's from a moment before.
  public static func decide(_ inputs: Inputs) -> Decision {
    if inputs.dewInFront || inputs.openerHasKeyboard || inputs.personAsked { return .take }
    if inputs.agentInput { return .refuse }
    return inputs.personInput ? .take : .showWithout
  }

  /// The rule for a panel opening now from `opener` (nil: one of its own, as Quick Search is).
  public static func decide(opener: NSWindow?, personAsked: Bool) -> Decision {
    decide(Inputs(dewInFront: dewInFront, openerHasKeyboard: opener.map(hasMacKeyboard) ?? false, personInput: personInputNow(),
                  personAsked: personAsked, agentInput: AgentInput.isActive))
  }

  /// Whether `window` has the Mac's keyboard with Dew behind: one of these panels that is key (the person typing in Quick
  /// Search). A regular window can't have it then; one that reads key inside Dew (a background test's) doesn't count.
  static func hasMacKeyboard(_ window: NSWindow) -> Bool {
    window.isKeyWindow && window.styleMask.contains(.nonactivatingPanel)
  }

  // MARK: Dew in front

  /// Dew is the app in front for macOS, or a test says it is (`frontOverride`).
  public static var dewInFront: Bool { frontOverride ?? systemFront() }

  /// The app's own answer in place of macOS's: background test runs count as in front by default (their posted input is
  /// "the person's", so popovers they open still take the keyboard there, and stay the tests' to check), and a test of
  /// this rule puts Dew behind. Set only by the test runner.
  public static var frontOverride: Bool? {
    didSet { if frontOverride != oldValue { FrontApp.shared.refresh() } }
  }

  /// `NSApp.isActive`, or the test runner's answer (`frontOverride`): for what Dew shows only while it is the active app
  /// (a page's hover card, a row's tooltip), so a background test run, which counts as Dew in front, sees it as a person
  /// with Dew in front does. Product code reading `NSApp.isActive` for that reads this instead.
  @MainActor public static var appIsActive: Bool { frontOverride ?? NSApp.isActive }

  /// LaunchServices' answer for this app (`NSRunningApplication.current.isActive`). Measured on a test Mac (macOS
  /// 27.2.1, 2026-11-22): false while a panel holds the keyboard over another app (only `NSApp.isActive` reads true then),
  /// and already true at a click that brings Dew forward, where `NSWorkspace.frontmostApplication` and `NSApp.isActive`
  /// come about 30 ms later (as fresh as the window server's front process, `CPSGetFrontProcess`, and public).
  static func systemFront() -> Bool {
    NSRunningApplication.current.isActive
  }

  /// `dewInFront`, observable: what waits for Dew to come forward reads it (`NewExtensionGhost`), or hears
  /// `cameForward` (the translator's offer).
  @MainActor @Observable public final class FrontApp {
    public static let shared = FrontApp()
    public private(set) var isFront: Bool
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
      isFront = PanelKeyboard.dewInFront
      let workspace = NSWorkspace.shared.notificationCenter
      for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
        observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated { FrontApp.shared.refresh() }
        })
      }
      // AppKit's own a moment later: whichever comes first.
      for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated { FrontApp.shared.refresh() }
        })
      }
    }

    /// Reads it again; posts `cameForward` when Dew has just come forward.
    public func refresh() {
      let now = PanelKeyboard.dewInFront
      guard now != isFront else { return }
      isFront = now
      if now { NotificationCenter.default.post(name: PanelKeyboard.cameForward, object: nil) }
    }
  }

  /// Dew just came forward (`FrontApp`).
  public static let cameForward = Notification.Name("PanelKeyboard.cameForward")

  // MARK: The person's input

  /// Whether an event is an agent's (`WindowInput.isAgents`, set by the app): its input isn't the person's.
  public static var isAgentsEvent: @MainActor (NSEvent) -> Bool = { _ in false }

  /// How recent the person's click or key has to be to count as what opened it.
  static let personInputWindow: TimeInterval = 1

  static let personEvents: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                     .otherMouseDown, .otherMouseUp, .keyDown, .keyUp]

  /// The event being handled, or the last one, is the person's own click or key in a Dew window, just now.
  static func personInputNow() -> Bool {
    guard let event = NSApp.currentEvent else { return false }
    return isPersonInput(type: event.type, inWindow: event.windowNumber != 0, age: ProcessInfo.processInfo.systemUptime - event.timestamp,
                         byAgent: isAgentsEvent(event))
  }

  public static func isPersonInput(type: NSEvent.EventType, inWindow: Bool, age: TimeInterval, byAgent: Bool) -> Bool {
    personEvents.contains(type) && inWindow && age >= 0 && age < personInputWindow && !byAgent
  }

  // MARK: Refusing an agent

  /// The exit status of a command whose panel was refused (`dew`'s exit statuses).
  public static let refusalExitCode: Int32 = 18

  /// An agent's input would open `what` ("a popover", "Quick Search") while Dew is behind: the command says so and
  /// fails (`AgentInput.Command.refusedKeyboard`, that command's own).
  public static func refuse(_ what: String) {
    AgentInput.refuseKeyboard(refusal(what))
  }

  public static func refusal(_ what: String) -> String {
    "that opens \(what), which would take the person's keyboard from the app they're using while Dew is behind it, "
      + "so Dew didn't open it: ask the person in your chat to bring Dew forward, then try again"
  }
}

/// An offer that opens by itself (the translator's), held while Dew is behind and made when it comes forward, if the page
/// it was for is still the one showing; otherwise dropped.
public struct PendingOffer<Page: Equatable>: Equatable {
  public private(set) var page: Page?

  public init() {}

  /// Holds the offer for `page` (a later one replaces it: only the page showing can have it).
  public mutating func hold(_ page: Page) { self.page = page }

  /// Dew came forward: the held page if it's the one showing now (`current`), and nothing held either way.
  public mutating func take(showing current: Page?) -> Page? {
    defer { page = nil }
    guard let page, page == current else { return nil }
    return page
  }
}
