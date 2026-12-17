import Foundation

/// What the sidebar's strip shows for a workspace (`SidebarPlacement.top`; docs/sidebar-placement.md,
/// B's "families"): one even pill per page with its subpages and one per folder, the nesting in drop-downs. In the
/// list's order: the pinned pages first as icons (the Pinned section), then Main's pages and folders as they show in the
/// list, then the Side section's pages. A folder's pill stands where its first page is (or its anchor, without pages,
/// at Main's end); its pages and dividers are in its drop-down.
public enum SidebarStripItem: Identifiable, Equatable {
  /// A pinned page, shown as its icon only (the Pinned section's), and its subpages (in its drop-down).
  case pinned(BrowserTab, subpages: [BrowserTab])
  /// A Main page and its subpages (a pill; its subpages in its drop-down).
  case page(BrowserTab, subpages: [BrowserTab])
  /// A folder of Main pages with its dividers and runs of loose pages in their displayed order (2026-12-07).
  case folder(PageFolder, sections: [FolderLayout.Section])
  /// A Side (split screen) page and its subpages, after the strip's "Side" label.
  case side(BrowserTab, subpages: [BrowserTab])

  public var id: UUID {
    switch self {
    case .pinned(let tab, _), .page(let tab, _), .side(let tab, _): return tab.id
    case .folder(let folder, _): return folder.id
    }
  }

  /// Every page the item holds, its own first.
  public var pages: [BrowserTab] {
    switch self {
    case .pinned(let tab, let subs), .page(let tab, let subs), .side(let tab, let subs): return [tab] + subs
    case .folder(_, let sections): return sections.flatMap { $0.families.flatMap(\.tabs) }
    }
  }

  /// The pages its drop-down lists (subpages, or a folder's pages): none for a page without subpages.
  public var hasDropDown: Bool {
    switch self {
    case .pinned(_, let subs), .page(_, let subs), .side(_, let subs): return !subs.isEmpty
    case .folder: return true
    }
  }

  public static func == (a: Self, b: Self) -> Bool {
    switch (a, b) {
    case (.pinned(let x, let s), .pinned(let y, let t)), (.page(let x, let s), .page(let y, let t)),
         (.side(let x, let s), .side(let y, let t)):
      return x === y && s.elementsEqual(t, by: ===)
    case (.folder(let f, let left), .folder(let g, let right)):
      return f === g && left.elementsEqual(right) { a, b in
        a.divider === b.divider && a.families.elementsEqual(b.families) { $0.tabs.elementsEqual($1.tabs, by: ===) }
      }
    default: return false
    }
  }
}

@MainActor
public enum SidebarStripItems {
  /// The strip's items for `workspace`, in the list's order (`FolderLayout.entries`: a folder where its first page is, an
  /// empty one at its anchor).
  public static func items(for workspace: Workspace) -> [SidebarStripItem] {
    var items: [SidebarStripItem] = []
    var pinned: [SidebarStripItem] = []
    for entry in FolderLayout.entries(of: workspace) {
      switch entry {
      case .page(let family):
        let subpages = family.tabs.filter { $0 !== family.root }
        // A pinned page is its icon at the strip's start; its subpages are in its drop-down and the ☰ list.
        if PinnedSection.contains(family.root) {
          pinned.append(.pinned(family.root, subpages: subpages))
        } else {
          items.append(.page(family.root, subpages: subpages))
        }
      case .folder(let folder, let sections):
        let item = SidebarStripItem.folder(folder, sections: sections)
        // A pinned folder is the Pinned section's, before its line, as in the list (still a folder's pill and drawer).
        if PinnedSection.isPinned(folder) {
          pinned.append(item)
        } else {
          items.append(item)
        }
      }
    }
    let side = workspace.secondaryTabs
    for tab in side where tab.parent == nil {
      items.append(.side(tab, subpages: side.filter { $0.parent === tab }))
    }
    return pinned + items
  }

}

extension SidebarStripItem {
  /// In the Pinned section, before the strip's line: a pinned page, or a pinned folder (`PinnedSection.isPinned`).
  @MainActor public var inPinnedSection: Bool {
    switch self {
    case .pinned: return true
    case .folder(let folder, _): return PinnedSection.isPinned(folder)
    case .page, .side: return false
    }
  }
}

@MainActor
extension SidebarStripItems {
  /// The item holding `tab` (the one its pill stands for), if any.
  public static func item(holding tab: BrowserTab, in items: [SidebarStripItem]) -> SidebarStripItem? {
    items.first { $0.pages.contains { $0 === tab } }
  }

  /// The pills' widths in `room` points, as Chrome's and Safari's tabs shrink: each as wide as `ideal`, all shrinking
  /// evenly as pages come; under `least` the shown pill keeps `least` and the others go on shrinking evenly, down to
  /// their icon (`icon` wide). Only past that does the caller scroll. `cap` (a pill closed under the pointer,
  /// `StripPills.heldWidth`) keeps them from growing until the pointer leaves, so the next pill's ✕ stays under it.
  /// `count` pills, `selected` the shown one's index (if any), `spacing` between them.
  public static func pillWidths(count: Int, selected: Int?, room: CGFloat, ideal: CGFloat = 180, least: CGFloat = 112,
                                icon: CGFloat = 36, spacing: CGFloat = 4, cap: CGFloat? = nil) -> [CGFloat] {
    guard count > 0 else { return [] }
    let top = max(icon, min(ideal, cap ?? ideal))
    let gaps = spacing * CGFloat(count - 1)
    let even = ((room - gaps) / CGFloat(count)).rounded(.down)
    guard even < least, let selected, count > 1 else { return Array(repeating: max(icon, min(top, even)), count: count) }
    let shown = min(top, least)
    let others = max(icon, min(top, ((room - gaps - shown) / CGFloat(count - 1)).rounded(.down)))
    return (0..<count).map { $0 == selected ? shown : others }
  }
}
