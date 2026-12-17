#if DEW_E2E
import DewCore

// The harness's state the app itself sets or draws by: in the app, so it needs no call into the harness's bundle.

/// What drew the New Page / empty workspace backdrop: the app sets this as it starts and
/// each time it draws: `RenderBox`, `public (DEW_GRADIENT_PUBLIC=1)` (its Core Graphics path, asked for), or `fallback`
/// (RenderBox unavailable).
enum E2EBackdropPath {
  nonisolated(unsafe) static var current = "RenderBox (SwiftUI)"
}

/// `--e2e-screenshots-appear-active` in an E2E run: Dew draws as in front (`E2EScreenshotsAppearActive` forces AppKit's
/// answers).
enum E2EAppearsActive {
  nonisolated static let enabled = TestLaunch.has("e2e-screenshots-appear-active") && TestLaunch.value("e2e") != nil
}
#endif
