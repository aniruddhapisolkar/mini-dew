import CoreGraphics
import Foundation

/// Layout constants: the margin, radius and sidebar widths, the top bar, handle and divider, tab and workspace rows,
/// the right panel, windows, modals and notifications.
public enum Metrics {
  // MARK: Frame
  /// Card inset from the window edges and gap between cards.
  public static let appMargin: CGFloat = 8
  /// Content card / hole radius (= margin).
  public static let appCornerRadius: CGFloat = 8

  // MARK: Sidebar
  public static let sidebarMinWidth: CGFloat = 180
  public static let sidebarMaxWidth: CGFloat = 350
  /// 0.9 × max.
  public static let sidebarDefaultWidth: CGFloat = 315

  // MARK: Top bar
  /// Under the window's 8 pt margin: 8 pt, the 30 pt row, 8 pt (`TopBar.rowTop`), giving a 46 pt card band whose row
  /// middle (and stoplights' vertical center) is 31 pt down (27 pt edge to edge).
  public static let topBarHeight: CGFloat = 54
  public static let topBarRowHeight: CGFloat = 30
  /// Vertical offset from the middle of the strip under the margin (0: symmetric 8 + 30 + 8 padding).
  public static let topBarRowLift: CGFloat = 0
  public static let topBarButtonMaxWidth: CGFloat = 28
  public static let topBarButtonHeight: CGFloat = 28
  public static let topBarButtonCornerRadius: CGFloat = 6
  public static let topBarPlateGap: CGFloat = 4
  public static let topBarSymbolSize: CGFloat = 16
  /// Ask Dew in the sidebar's row: "Ask Dew" on a raised glass key, 24 pt tall in the
  /// row's 28, at the Lazy Search highlighted row's radius 8; 10 pt either side of the words, 7 either side of the glyph
  /// it shows instead where the row is too narrow for them (a 210 pt sidebar or narrower). Tips ring the key, not the 28 pt.
  public static let dewAgentKeyHeight: CGFloat = 24
  public static let dewAgentKeyCornerRadius: CGFloat = 8
  public static let dewAgentKeyWordsInset: CGFloat = 10
  public static let dewAgentKeyGlyphInset: CGFloat = 7
  public static let dewAgentKeyGlyphSize: CGFloat = 15
  /// Custom stoplights, sized and spaced as macOS draws its own (measured from `standardWindowButton`): 14 pt lights
  /// 9 pt apart on macOS 26 and later, 12 pt 8 pt apart on macOS 15.
  public static let stoplightSize: CGFloat = {
    if #available(macOS 26, *) { return 14 }
    return 12
  }()
  public static let stoplightSpacing: CGFloat = {
    if #available(macOS 26, *) { return 9 }
    return 8
  }()
  /// The close light's center from the window's left edge: 26 pt, where macOS's unified toolbar (Finder's, for one) puts it on
  /// macOS 15 and 26 alike (the window's top is 26 pt above it there too).
  public static let stoplightCenterInset: CGFloat = 26
  /// Full-screen top-bar shift under the menu bar.
  public static let shiftTopBarAmount: CGFloat = 52
  public static let faviconSize: CGFloat = 15
  public static let faviconCornerRadius: CGFloat = 3.2

  // MARK: BrowserTab rows
  /// The pill.
  public static let tabPillHeight: CGFloat = 36
  /// Pill + 2 above and below.
  public static let tabRowPitch: CGFloat = 40
  public static let tabRowCornerRadius: CGFloat = 10
  public static let leftIconWidth: CGFloat = 25
  public static let tabPadding: CGFloat = 5
  /// A row's favicon from the pill's left edge (padding + the icon slot's margin, 10): the tab column's content edge,
  /// where the workspace title starts.
  public static let tabContentInset: CGFloat = tabPadding + (leftIconWidth - faviconSize) / 2
  public static let subTabIndent: CGFloat = 30
  public static let tabActionCornerRadius: CGFloat = 6

  // MARK: Workspaces
  /// Height of the name field and icon of the Workspace Settings popover.
  public static let workspaceTitleHeight: CGFloat = 35
  /// The workspace title section's icon (above the first page, at a page row's size).
  public static let workspaceTitleIconSize: CGFloat = 18
  public static let workspaceTileSize: CGFloat = 38
  /// Tile + 3 padding each side.
  public static let workspaceTilePitch: CGFloat = 44

  // MARK: Right panel (split screen)
  public static let rightPanelMinWidth: CGFloat = 200
  /// Max right-panel width as a fraction of the window width.
  public static let rightPanelMaxFraction: CGFloat = 0.40
  /// Resize handle pill.
  public static let handleSize = CGSize(width: 4, height: 40)

  // MARK: Windows
  /// 600 wide fits a half-screen tile (or Split View) on a 1280 pt display, 380 tall about a quarter tile on an 800 pt one.
  public static let windowMinSize = CGSize(width: 600, height: 380)
  /// The signed-out window: the sign-in card, not resizable.
  public static let signInWindowSize = CGSize(width: 940, height: 560)
  public static let miniWindowDefault = CGSize(width: 600, height: 600)
  public static let miniWindowMin = CGSize(width: 400, height: 400)

  // MARK: Modals & toasts
  /// `window.open` popup modal (548 × 548).
  public static let popupModalSize = CGSize(width: 548, height: 548)
  public static let modalWidthSkinny: CGFloat = 300
  public static let modalWidthWide: CGFloat = 590
}

// MARK: - Animations

/// How long the app's animations are, wherever there is one: every move plays in `factor` of its designed length, on
/// the same curve with the same bounce. A spring keeps its damping and plays `1 / factor` as fast (its response ×
/// `factor`); a timed curve's duration, and a delay inside an animation, × `factor`.
///
/// Where it applies:
/// - every SwiftUI animation through `AnimationPolicy` (`animationWrapper`, `withAppAnimation`, `AnimationPolicy.app(_:)`,
///   `animationPolicy(_:)`), so an animation written the house way gets it with nothing more;
/// - Core Animation and AppKit motions take `Motion.duration(_:)` / `Motion.response(_:)`;
/// - the few SwiftUI animations that skip the policy on purpose take `Motion.scaled(_:)`.
/// This part is Foundation only (the app compiles it too); `Motion.scaled` and the presets rebuilt for AppKit
/// are in `Animation.swift`, the system's Reduce Motion in `Motion+ReduceMotion.swift`.
/// Loops (pulses, shimmers, spinners, glows) keep their period, and waits before a motion (hover rests, dismiss times)
/// keep theirs: neither is a move. The first-launch intro (`FirstLaunchIntro`, `GlassIntro`, `SignInIntro`) takes none of
/// it, deliberately: the intro always plays as designed. With "Allow Animations" off, or Reduce Motion
/// on, every animation keeps its designed length (`effectiveFactor`), so what animates then, and how, is as before: the
/// policy's animations are instant with animations off, and the few that animate anyway (`Motion.scaled`, AppKit's)
/// play as designed. Developer mode's Speed, while it slows only Dew's moves, multiplies on top (`developerFactor`,
/// `DeveloperSpeed`), whatever the above: 1 (Normal) unless a developer set it.
public enum Motion {
  /// The share of each animation's designed length it plays in, Reduce Motion aside (`effectiveFactor`). Only tests
  /// change it (to compare with 1).
  public nonisolated(unsafe) static var factor: Double = 0.75

  /// Tests only: stands in for the system's Reduce Motion (nil: the system's).
  public nonisolated(unsafe) static var reduceMotionOverride: Bool?

  /// Whether Reduce Motion is on: then every animation plays as designed, so what it reduces or keeps is unchanged.
  public static var reduceMotion: Bool { reduceMotionOverride ?? SystemReduceMotion.value }

  /// Whether "Allow Animations" is on (`AnimationPolicy.app` keeps it).
  public nonisolated(unsafe) static var animationsAllowed = true

  /// Developer mode's Speed while it slows only Dew's moves (`Preferences.developerMovesFactor`): every move's length ×
  /// this, on top of the app's. 1 (Normal) unless a developer chose a speed; the app sets it from the preference.
  public nonisolated(unsafe) static var developerFactor: Double = 1

  /// The app's own factor: `factor`, or 1 with Reduce Motion on or "Allow Animations" off (as designed: as before).
  public static var designFactor: Double { reduceMotion || !animationsAllowed ? 1 : factor }

  /// The factor in effect now: the app's (`designFactor`) × developer mode's (`developerFactor`).
  public static var effectiveFactor: Double { designFactor * developerFactor }

  /// How much faster than designed an animation plays.
  public static var speed: Double { 1 / effectiveFactor }

  /// A timed motion's length (or a delay inside it), in seconds.
  public static func duration(_ seconds: Double) -> Double { seconds * effectiveFactor }

  /// A spring's response (SwiftUI's `response`, Core Animation's stiffness (2π / response)²), in seconds.
  public static func response(_ seconds: Double) -> Double { seconds * effectiveFactor }
}

/// The "Enable animations" preference (`Preferences.enableAnimations`, default on).
public struct AnimationPolicy: Equatable, Sendable {
  public var enabled: Bool

  public init(enabled: Bool = true) {
    self.enabled = enabled
  }

  public static let enabled = AnimationPolicy(enabled: true)
  public static let disabled = AnimationPolicy(enabled: false)
}

public extension AnimationPolicy {
  /// The app's policy from the "Allow Animations" preference, for code outside view bodies (`withAppAnimation`). The
  /// app keeps it in sync with the preference.
  @MainActor static var app = AnimationPolicy() {
    didSet { Motion.animationsAllowed = app.enabled }
  }
}
