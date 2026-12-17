import Foundation

/// What a page row's pill shows and whether it's embossed like a favorite
/// tile, worked out in one place.
/// - In the current workspace: the active page (and the drag placeholder) in the section's tint, a hovered page in the
///   hover fill (two thirds of the tint), the other page in a pane (the main page unless a favorite is shown over it, or
///   the side page) in gray.
/// - In another workspace's list: a hovered page in the tint, its active page in gray.
/// - Embossed: the active page, and in the current workspace a hovered page (lifted under the pointer)
///   and the other page on screen: the main page, or the side page while the split screen shows it (with the split
///   screen closed it keeps its gray, flat). Never the drag placeholder.
/// - The Agents hub: only the page with the keyboard is lit, the chat or the side page; the other pane's page is plain,
///   neither gray nor embossed.
///   With the split screen closed, the chat.
public struct TabRowPill: Equatable, Sendable {
  public enum Fill: Equatable, Sendable {
    case none, tint, hover, gray
  }

  public var fill: Fill
  public var isEmbossed: Bool
}

extension TabRowPill {
  /// `inCurrentWorkspace`, `favoriteOpen` and `sideShown` are evaluated lazily so ordinary inactive, unhovered rows don't
  /// depend on workspace-switch, favorite or split-screen state.
  public init(isActive: Bool, isPrimary: Bool, isSecondary: Bool, inCurrentWorkspace: @autoclosure () -> Bool,
              favoriteOpen: @autoclosure () -> Bool, sideShown: @autoclosure () -> Bool, hovered: Bool,
              isDragPlaceholder: Bool, agentsHub: @autoclosure () -> Bool = false) {
    if !isActive && !isPrimary && !isSecondary && !hovered && !isDragPlaceholder {
      fill = .none
      isEmbossed = false
      return
    }
    let inCurrent = inCurrentWorkspace()
    let favorite = isPrimary && favoriteOpen()
    let inPane = (isPrimary && !favorite) || isSecondary
    var isActive = isActive
    if inCurrent && inPane && agentsHub() {
      // With the split screen closed only the chat is on screen: its row is the lit one, whichever pane last had the
      // keyboard (⌘→ leaves it on the side pane).
      if !sideShown() { isActive = isPrimary && !favorite }
      if !isActive && !hovered && !isDragPlaceholder {
        fill = .none
        isEmbossed = false
        return
      }
    }
    if inCurrent {
      if isActive || isDragPlaceholder || hovered {
        fill = !isActive && hovered ? .hover : .tint
      } else {
        fill = inPane ? .gray : .none
      }
    } else {
      fill = hovered ? .tint : isActive ? .gray : .none
    }
    isEmbossed = !isDragPlaceholder
      && (isActive || inCurrent && (hovered || (isPrimary && !favorite) || (isSecondary && sideShown())))
  }

  /// `tab`'s pill. A favorite open over the current workspace's main page: `favoriteOpen`, the window's own (more windows),
  /// else read from the tab's library.
  @MainActor
  public init(tab: BrowserTab, currentWorkspace: @autoclosure () -> Workspace?, favoriteOpen: @autoclosure () -> Bool? = nil,
              sideShown: @autoclosure () -> Bool, hovered: Bool, isDragPlaceholder: Bool) {
    self.init(tab: tab, inCurrentWorkspace: tab.workspace === currentWorkspace(), favoriteOpen: favoriteOpen(),
              sideShown: sideShown(), hovered: hovered, isDragPlaceholder: isDragPlaceholder)
  }

  /// `tab`'s pill, its workspace being the window's current one or not (`inCurrent`).
  /// Checks `tab.isPrimary`/`tab.isSecondary` first so inactive rows never observe `focusedOn`, `activeFavorite` or `sideShown`.
  @MainActor
  public init(tab: BrowserTab, inCurrentWorkspace inCurrent: @autoclosure () -> Bool,
              favoriteOpen: @autoclosure () -> Bool? = nil, sideShown: @autoclosure () -> Bool,
              hovered: Bool, isDragPlaceholder: Bool) {
    let primary = tab.isPrimary
    let secondary = tab.isSecondary
    if !primary && !secondary {
      self.init(isActive: false, isPrimary: false, isSecondary: false, inCurrentWorkspace: inCurrent(),
                favoriteOpen: false, sideShown: sideShown(), hovered: hovered, isDragPlaceholder: isDragPlaceholder)
      return
    }
    let current = inCurrent()
    let favorite = primary && current && (favoriteOpen() ?? (tab.workspace?.library?.activeFavorite != nil))
    let active: Bool
    if tab.workspace?.liveState.focusedOn == .secondary {
      // A main page with a side page attached is one row for both (`Workspace.attachedSide`): active while either is,
      // so the side page in front keeps the row's pill as it is, never the other pane's gray.
      active = secondary || primary && !tab.displayInSideView && tab.workspace?.isAgents == false
        && tab.workspace?.secondaryTab.map { $0.attachedToID == tab.id && !$0.liveState.pendingDeletion } == true
    } else {
      active = !favorite && primary
    }
    self.init(isActive: active, isPrimary: primary, isSecondary: secondary, inCurrentWorkspace: current,
              favoriteOpen: favorite, sideShown: sideShown(), hovered: hovered, isDragPlaceholder: isDragPlaceholder,
              agentsHub: tab.workspace?.isAgents == true)
  }
}
