import AppKit
import DewCore

/// Whether the press `acceptsFirstMouse(for:)` is asked about is the one that brings an inactive Dew window forward: a
/// paired row's side half takes no click from it, and divider rows, tiles and favorites no drag.
/// Page and folder rows don't ask: both drag from that press, with another of Dew's windows key and with Dew behind
/// another app (`ui-sidebar-activation`).
///
/// In a background E2E run (`--e2e-background`) Dew is never the active app and its window never key, so every posted
/// press read as an activating one and no posted drag of a row, folder, divider, favorite or tile started. There the app
/// counts as in front, as `E2EVirtualPointer` has it: no press is activating.
@MainActor
enum ActivatingPress {
  static func isActivating(in window: NSWindow?) -> Bool {
    guard !TestLaunch.isBackground else { return false }
    return !(window?.isKeyWindow ?? true) || !NSApp.isActive
  }
}
