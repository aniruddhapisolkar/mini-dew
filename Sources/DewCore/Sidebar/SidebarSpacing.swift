import CoreGraphics
import Foundation

/// Settings › Appearance › Look "Sidebar spacing" (`dew settings sidebar-spacing`): vertical density of page rows,
/// folders, dividers, and section breaks in the sidebar, this Mac's only (not synced: screens differ).
///
/// Both stops keep one steady row pitch (`36 pt` Default matching Aside; `40 pt` Spacious matching today's app) with
/// crisp `6 pt` inter-pill breathing room (leaving ≥4 pt clear after Dew's raised keycap foot) and one visual-edge
/// hierarchy across every chrome transition:
/// - Inside a group (page ↔ page, hovered open folder pill → its card): `6 pt` (`~4 pt` clear after shadow)
/// - Under a header (workspace title → first page or Main, Main/Side → first row): `~25 pt` baseline-to-cap (`~14 pt` to a selected pill)
/// - Across the 22 pt Tidy/Clear actions bar: exact `1.0× rowPitch` center-to-center (`36 pt` / `40 pt`) everywhere
/// - Exiting a carved folder card: `12 pt` Default / `14 pt` Spacious outer bottom margin so the card's solid edge behaves
///   identically to a plain row's text exit (`~25.5 pt` to next sibling, `~30 pt` to Tidy/Clear, `~32.5 pt` to Side)
/// - Entering a major boundary (Favorites → title `~32 pt`, Main → Side `~32.5–33.5 pt`): clearly wider than header-to-content
public enum SidebarSpacing: String, Sendable, CaseIterable, Codable {
  case `default`, spacious

  /// What Settings and the command bar call it.
  public var title: String {
    switch self {
    case .default: return "Default"
    case .spacious: return "Spacious"
    }
  }

  /// Base height of a page, folder, divider, or New Page pill before Text size scaling (`DewType.height`).
  /// Leaves `6 pt` between pills (`~4.5 pt` clear after the selected pill's raised key-foot/shadow).
  public var pillHeight: CGFloat {
    switch self {
    case .default: return 30
    case .spacious: return 34
    }
  }

  /// Vertical gap between consecutive pills (`pillInset` above and below each pill inside its row).
  public var pillGap: CGFloat { 6 }

  /// Room above and below a pill inside its row (half of `pillGap`: whole integer `3 pt`).
  public var pillInset: CGFloat { pillGap / 2 }

  /// Base pitch of a sidebar row before Text size scaling (`36 pt` Default, `40 pt` Spacious).
  public var rowPitch: CGFloat { pillHeight + pillGap }

  /// Inner vertical padding for icon slots and hover action buttons inside a pill (`24 pt` in Default, `26 pt` in Spacious).
  public var pillVerticalPadding: CGFloat {
    switch self {
    case .default: return 3
    case .spacious: return 4
    }
  }

  /// Base height of the workspace title pill (`32 pt` Default, `36 pt` Spacious) so the 30 pt workspace bubble fits cleanly.
  public var titleHeight: CGFloat {
    switch self {
    case .default: return 32
    case .spacious: return Metrics.tabPillHeight
    }
  }

  /// Favorites bottom edge to the workspace title pill top (`22 pt` Default → `32 pt` to title cap; `26 pt` Spacious → `38 pt`),
  /// wider than title-to-first-page so the workspace title clearly belongs to its pages rather than the Favorites grid.
  public var favoritesToTitle: CGFloat {
    switch self {
    case .default: return 22
    case .spacious: return 26
    }
  }

  /// Workspace title pill bottom to a first pinned page's pill top (`4 pt` Default → `~25.5 pt` title baseline to page cap,
  /// `~14.5 pt` to a selected pill; `6 pt` Spacious), matching the Main/Side header → first-row rhythm.
  public var titleToFirstPage: CGFloat {
    switch self {
    case .default: return 4
    case .spacious: return 6
    }
  }

  /// Workspace title pill bottom to the top-of-list "Main" section label row (`6 + 5 = 11 pt` → `~25.5 pt` baseline to cap
  /// in Default; `7 + 6 = 13 pt` in Spacious), matching title-to-first-page.
  public var titleToMainHeader: CGFloat {
    switch self {
    case .default: return 6
    case .spacious: return 7
    }
  }

  /// Room between the 22 pt Tidy / Clear actions bar and the adjacent pill (`10 pt` Default, `12 pt` Spacious), giving
  /// `actionsRoomBelow = 7 pt` / `9 pt` so the actions row matches `1.0× rowPitch` (`7 + 22 + 7 = 36`, `9 + 22 + 9 = 40`).
  public var actionsToFirstPage: CGFloat {
    switch self {
    case .default: return 10
    case .spacious: return 12
    }
  }

  /// Workspace title pill bottom to the 22 pt Tidy / Clear actions bar (`titleHeight / 2 + titleToActions + 11 == rowPitch`:
  /// `16 + 9 + 11 = 36 pt` Default, `18 + 11 + 11 = 40 pt` Spacious).
  public var titleToActions: CGFloat {
    switch self {
    case .default: return 9
    case .spacious: return 11
    }
  }

  /// Room above the 22 pt Tidy / Clear actions bar directly under the "Main" section label (no pinned pages): zero extra
  /// room on top of the header's own bottom padding so the hairline sits cleanly under "Main" without drifting.
  public var actionsTopRoomAfterHeader: CGFloat { 0 }

  /// Outer top margin above a carved folder card's top edge (`3 pt` + open folder row's `3 pt` `pillInset` = `6 pt`
  /// pill-to-card gap, leaving `~4 pt` clear after a hovered folder pill's shadow).
  public var cardOuterTop: CGFloat { 3 }

  /// Outer bottom margin below a carved folder card's bottom edge (`12 pt` Default, `14 pt` Spacious) so the card's solid
  /// border provides the same visual exit clearance as a plain page row's baseline to the next sibling (`~25.5 pt`),
  /// Tidy/Clear hairline (`~30 pt`), or mid-list section header (`~32.5 pt`).
  public var cardOuterBottom: CGFloat {
    switch self {
    case .default: return 12
    case .spacious: return 14
    }
  }

  /// Base height of a section header row ("Main", "Side", hub sections) before Text size scaling (whole even points).
  /// Every section label (`15 pt` line box) keeps identical room below (`8 pt` Default / `9 pt` Spacious → `~14 pt` baseline
  /// to a selected pill, `~25 pt` to unselected text), while mid-list headers keep generous ~32.5–33.5 pt above.
  public func sectionHeaderHeight(atTop: Bool) -> CGFloat {
    switch self {
    case .default: return atTop ? 28 : 40
    case .spacious: return atTop ? 30 : 42
    }
  }

  /// Label top inset inside a section header's base block (`5 + 15 + 8 = 28` / `17 + 15 + 8 = 40` in Default;
  /// `6 + 15 + 9 = 30` / `18 + 15 + 9 = 42` in Spacious).
  public func sectionHeaderLabelTop(atTop: Bool) -> CGFloat {
    switch self {
    case .default: return atTop ? 5 : 17
    case .spacious: return atTop ? 6 : 18
    }
  }
}

/// Live sidebar spacing state (`SidebarSpacing`), mirroring `DewType` so every open window re-lays out its sidebar rows,
/// sticky headers, and drag geometry in the same frame when the setting changes.
@MainActor
public enum DewSidebarSpacing {
  /// The active spacing mode. Written through `apply` on the main thread; readable from layout helpers anywhere.
  public nonisolated(unsafe) private(set) static var current: SidebarSpacing = .default

  /// Posted after `current` changes and every observer has run.
  public static let didChange = Notification.Name("DewSidebarSpacing.didChange")

  private final class Observer {
    weak var owner: AnyObject?
    let action: @MainActor () -> Void
    init(owner: AnyObject, action: @escaping @MainActor () -> Void) {
      self.owner = owner
      self.action = action
    }
  }

  private static var observers: [Observer] = []

  /// Runs `action` after every spacing change, for as long as `owner` lives.
  public static func observe(_ owner: AnyObject, _ action: @escaping @MainActor () -> Void) {
    observers.removeAll { $0.owner == nil }
    observers.append(Observer(owner: owner, action: action))
  }

  /// Applies `spacing` live to all observers.
  public static func apply(_ spacing: SidebarSpacing) {
    guard spacing != current else { return }
    current = spacing
    observers.removeAll { $0.owner == nil }
    for entry in observers { entry.action() }
    NotificationCenter.default.post(name: didChange, object: nil)
  }
}
