import AppKit
import DewCore

extension KeyboardMonitor {
  func scheduleRecentPagesReveal() {
    let state = pipeline.env.recentPages
    let openedAt = state.openedAt
    Task { @MainActor [weak state] in
      do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
      guard let state, state.isOpen, state.openedAt == openedAt else { return }
      state.reveal(now: ProcessInfo.processInfo.systemUptime)
    }
  }

  func handleRecentPagesKey(_ event: NSEvent) -> Bool {
    let state = pipeline.env.recentPages
    guard state.isOpen else { return false }
    if event.keyCode != 48, event.keyCode != 53 {
      let flags = KeyEvent(event).relevantModifiers
      let keys = pipeline.translator.shortcutCharacters(forKeyCode: event.keyCode, command: flags.contains(.command))
      for id in [CommandID.recentPageNext, .recentPagePrevious] {
        if pipeline.env.shortcuts.appMapping[id]?.contains(where: {
          $0.modifiers == flags && $0.key.character == keys.label
        }) == true {
          state.move(backwards: id == .recentPagePrevious)
          return true
        }
      }
    }
    switch event.keyCode {
    case 53: state.cancel()
    case 48: state.move(backwards: event.modifierFlags.contains(.shift))
    case 126: state.move(backwards: true)
    case 125: state.move(backwards: false)
    case 36, 76: pipeline.env.commitRecentPage()
    default: return true
    }
    return true
  }
}
