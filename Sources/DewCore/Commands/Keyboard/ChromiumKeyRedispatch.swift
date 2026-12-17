import AppKit

/// Chromium's re-dispatch of a key-down the page didn't handle.
///
/// For tabs Chrome creates itself (an extension's `chrome.tabs.create`, a Web Store post-install tab, …) the page lives
/// in a Chrome browser window (`BrowserNativeWidgetMac`) whose `HandleKeyboardEvent` re-dispatches every key-down the
/// renderer left unhandled — typed characters included — through that window's `CommandDispatcher`: the event is
/// retargeted to the Chrome window (same type, timestamp and key) and sent with `-[NSApplication sendEvent:]`. Inside
/// Chrome the Chrome window swallows it (`preSendEvent:`); here the page's view lives in a Dew window, so the event
/// reached the page a second time and every character was typed twice (report: Dashlane's web app, opened by the
/// Dashlane extension). Tabs Dew creates have no such browser window and are never re-dispatched.
///
/// A re-dispatch is recognized as a key event addressed to a Chromium command-dispatching window that isn't key while
/// the same event (type + timestamp) was already delivered by the keyboard pipeline. It must not be dispatched again;
/// for a key-down, Dew's own "page didn't handle it" second pass runs instead if the engine hasn't run it.
public enum ChromiumKeyRedispatch {
  /// Chromium's command-dispatching windows (ghost `CefWindow`s, Chrome browser windows) answer `-commandDispatcher`.
  @MainActor
  public static func isCommandDispatchingWindow(_ window: NSWindow) -> Bool {
    window.responds(to: NSSelectorFromString("commandDispatcher"))
  }

  /// - Parameters:
  ///   - eventWindow: `event.window`.
  ///   - keyWindow: `NSApp.keyWindow`.
  ///   - alreadyDelivered: the pipeline already handled a key event of this type with this timestamp.
  @MainActor
  public static func isRedispatch(type: NSEvent.EventType, eventWindow: NSWindow?, keyWindow: NSWindow?, alreadyDelivered: Bool) -> Bool {
    guard type == .keyDown || type == .keyUp, alreadyDelivered, let eventWindow, isCommandDispatchingWindow(eventWindow) else { return false }
    // A key Chromium window (DevTools, a Chrome dialog) receives its own key events normally.
    return !eventWindow.isKeyWindow && eventWindow !== keyWindow
  }
}
