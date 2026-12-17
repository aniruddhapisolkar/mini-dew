import AppKit
import DewCore

/// A page's picture in the screen share picker: the one Dew keeps of it (`PagePictures`, as the page's hover card shows
/// it), else one taken now of a live page with nothing protected in it (a capture makes protected video blink); nil:
/// its icon shows.
@MainActor
enum ScreenSharePictures {
  static func picture(of page: ScreenSharePicker.Page, app: AppState) async -> NSImage? {
    guard let tab = app.library.tab(withID: page.id) else { return nil }
    if let kept = PageHoverCardController.picture(of: tab, app: app), let image = NSImage(data: kept.jpeg) { return image }
    guard let handle = app.runtime.browser(for: tab), !handle.state.hasProtectedVideo else { return nil }
    return await handle.captureSnapshot()
  }
}
