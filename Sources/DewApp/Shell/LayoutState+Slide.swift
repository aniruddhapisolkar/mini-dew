import DewCore

extension LayoutState {
  /// Docks `layout`'s sidebar (`showDocked`) on ⌘←'s slide, the page moving over with it. The shell takes a turn's
  /// motion from the first change it sees in it, so what's still waiting to be laid out from earlier in the turn goes
  /// first (the window's settle at the end of a growth, a workspace switch): carried with them, the sidebar went out in
  /// one frame. A small window or focus mode does nothing here, as `showDocked`.
  @MainActor static func slideDocked(_ layout: LayoutState) {
    UpdateCycle.shared.flush()
    withAppAnimation(.fastSnap) { layout.showDocked() }
  }
}
