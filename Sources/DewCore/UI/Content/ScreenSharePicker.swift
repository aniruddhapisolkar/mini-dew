import Foundation

/// Dew's screen share picker (`MediaCaptureRequest.screenShare`): what it offers for one request and what it starts on.
/// Pages are the window's open Chromium pages (`Page`); a window or a screen is picked next in macOS's own picker. The
/// page's hints decide the rest, as Chrome's picker reads them: `preferCurrentTab` offers only the page that asked,
/// `selfBrowserSurface: "exclude"` leaves it out, `monitorTypeSurfaces: "exclude"` leaves out Entire screen,
/// `displaySurface` picks what is chosen first, and sound is offered only where the page asked for it.
public struct ScreenSharePicker: Equatable, Sendable {
  public struct Page: Equatable, Sendable, Identifiable {
    /// The page's id in the window (`BrowserTab.id`): its favicon and picture.
    public var id: UUID
    public var browser: BrowserID
    public var title: String
    /// Its site, under the picture.
    public var host: String
    public var isAskingPage: Bool
    public init(id: UUID, browser: BrowserID, title: String, host: String, isAskingPage: Bool = false) {
      self.id = id; self.browser = browser; self.title = title; self.host = host; self.isAskingPage = isAskingPage
    }
  }

  /// A row of the picker.
  public enum Choice: Hashable, Sendable {
    case page(UUID)
    case window
    case screen

    public var kind: ScreenShareKind {
      switch self {
      case .page: return .page
      case .window: return .window
      case .screen: return .screen
      }
    }
  }

  public let options: ScreenShareOptions
  /// The pages offered, in order (the page that asked last: sharing the meeting into itself is rarely what's meant).
  public let pages: [Page]
  public let offersWindow: Bool
  public let offersScreen: Bool

  /// `candidates`: the window's open Chromium pages that can be shown (the page that asked marked), in the window's order.
  public init(options: ScreenShareOptions, candidates: [Page]) {
    self.options = options
    var pages = options.offersPages ? candidates : []
    if options.thisPageOnly {
      pages = pages.filter(\.isAskingPage)
    } else if options.excludesAskingPage {
      pages = pages.filter { !$0.isAskingPage }
    }
    self.pages = pages.filter { !$0.isAskingPage } + pages.filter(\.isAskingPage)
    offersWindow = !options.thisPageOnly
    offersScreen = !options.thisPageOnly && options.offersScreens
  }

  /// "Share this page?": a page asking for itself (`preferCurrentTab`) gets the small card with only that page.
  public var isThisPageOnly: Bool { options.thisPageOnly }

  /// Every row, in order: the pages, then A window and Entire screen.
  public var choices: [Choice] {
    pages.map { .page($0.id) } + (offersWindow ? [.window] : []) + (offersScreen ? [.screen] : [])
  }

  /// Chosen when the picker opens: what the page prefers (`displaySurface`) where offered, else the first page, else A
  /// window. Nil when nothing can be shared (a page asking for itself that can't be shown).
  public var initialChoice: Choice? {
    switch options.preferred {
    case .window where offersWindow: return .window
    case .screen where offersScreen: return .screen
    default: break
    }
    if let first = pages.first { return .page(first.id) }
    return choices.first
  }

  public func page(_ id: UUID) -> Page? { pages.first { $0.id == id } }

  /// The sound box shows for a choice whose kind can share sound here.
  public func offersSound(for choice: Choice) -> Bool { options.sound(for: choice.kind) }

  /// What the sound row says instead of a box: the Mac's sound goes with a window or a screen whatever is picked
  /// (`ScreenShareOptions.sharesMacSound`).
  public func soundNote(for choice: Choice) -> String? {
    options.sharesMacSound && choice.kind != .page ? Self.macSoundNote : nil
  }

  /// The sound row keeps its place for every choice when any offers it (a box or the note), so the card's height and
  /// its buttons stay put as the choice moves (design rule S4).
  public var reservesSoundRow: Bool { choices.contains { offersSound(for: $0) || soundNote(for: $0) != nil } }

  /// The box starts on for a page (its own sound, as Chrome's "Also share tab audio"), off for a window or the Mac.
  public func soundOnByDefault(for choice: Choice) -> Bool { choice.kind == .page }

  /// What the engine is told for `choice`.
  public func source(for choice: Choice) -> ScreenShareSource? {
    switch choice {
    case .page(let id): return page(id).map { .page($0.browser) }
    case .window: return .window
    case .screen: return .screen
    }
  }

  // MARK: Copy

  public static let prompt = "Choose what to share"
  public static let thisPagePrompt = "Share this page?"
  public static let pagesSection = "Pages"
  public static let windowLabel = "A window"
  public static let screenLabel = "Entire screen"
  public static let windowIcon = "macwindow"
  public static let screenIcon = "display"
  public static let shareTitle = "Share"
  public static let refuseTitle = "Don't allow"

  /// The sound box's label for a choice.
  public static func soundLabel(for kind: ScreenShareKind) -> String {
    switch kind {
    case .page: return "Share this page's sound"
    case .window: return "Share the app's sound"
    case .screen: return "Share your Mac's sound"
    }
  }

  public static let macSoundNote = "Your Mac's sound is shared too."

  /// The sound row's speaker: on or off at a glance.
  public static func soundIcon(on: Bool) -> String { on ? "speaker.wave.2.fill" : "speaker.slash.fill" }

  /// Where the picture goes for a window or a screen: what happens next (macOS's own picker opens on Share).
  public static func nextStep(for kind: ScreenShareKind) -> String? {
    switch kind {
    case .page: return nil
    case .window: return "Click Share to pick a window"
    case .screen: return "Click Share to pick a screen"
    }
  }

  /// The gap from the site to "Choose what to share": tighter than a prompt card's (18 under the title's empty key row's
  /// 8, so 10 in all), the subtitle reading as the site's line.
  public static let promptTopPadding: CGFloat = 2

  // MARK: While sharing (page rows)

  /// The mark on the row of the page that shares, and of the page shown in it: a click stops the share, and under the
  /// pointer it turns into the stop glyph (as the mini-window button's way back does, `pip` ↔ `pip.exit`).
  public static let sharingIcon = "rectangle.inset.filled.on.rectangle"
  public static let stopIcon = "rectangle.on.rectangle.slash"
  public static let stopTitle = "Stop sharing"
  /// On other pages' rows while a page is shared (`ScreenShareState.canSwitch`): a swap, unlike the mark.
  public static let shareInsteadIcon = "rectangle.2.swap"
  public static let shareInsteadTitle = "Share this page instead"
  /// UI scenarios only: the page whose mark shows as under the pointer (a capture can't hover a button).
  @MainActor public static var scenarioStopHover: UUID?
}
