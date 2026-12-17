import DewCore

/// Runs a focus-mode toggle under its animation (RootView.swift's `withFocusModeToggle`): `curve`, nil with animations
/// off, marked so the shell keeps that curve over its implicit ones (`AnimationTransaction.Flags.focusModeToggle`).
/// slowSmooth for Focus's own key and button; the sidebar toggle's fastSnap when collapsing the sidebar enters Focus
/// (`CommandContext.toggleSidebarFocusIfNeeded`), so the sidebar moves as it does with the address on top.
@MainActor @discardableResult
func withFocusModeToggle<Result>(_ curve: Animation = .slowSmooth, _ body: () throws -> Result) rethrows -> Result {
  try AnimationTransaction.with(AnimationPolicy.app(curve), flags: .focusModeToggle, body)
}
