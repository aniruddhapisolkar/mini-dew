import AppKit
import ObjectiveC

/// Dew's own text fields say what they take before they take the keyboard, so macOS's AutoFill never guesses at them.
///
/// A field with no `contentType` is looked over by AppKit's AutoFill (`NSAutoFillHeuristicController`) as it becomes first
/// responder, and the first time in a launch its one-time-code card (`SPRoundedWindow`, from SafariPlatformSupport's
/// `displayOTPAutoFillRelativeToRect:…`) was ordered in empty and out again a frame or two later: a pale box flashing
/// over Lazy Search's results (traced 2026-11-27) and under Settings' search field when Settings was the first thing
/// opened after launch (seen 2026-11-30). A field with a content type gets the card for that type only, and `.URL`
/// gets none (both traced on macOS 26 and 27).
///
/// So every `NSTextField` (plain, secure, search) gets `.URL` as `NSWindow.makeFirstResponder(_:)` hands it the keyboard,
/// unless it already has a type: a field that wants AutoFill says which (Dew's sign-in code `.oneTimeCode`, its email
/// `.emailAddress`, a site's HTTP sign-in `.username` and `.password`). Dew's own password editor and Search Credentials
/// stay untyped on purpose: they edit Dew's saved logins, not the Mac's. Its field editor follows it. A multi-line
/// `NSTextView` (Dew Agent's input, a report's words) is left as it is: AutoFill made no card for one taking the keyboard
/// first in a launch, on macOS 26 or 27 (`ui-autofill-card`, 2026-11-30), and prose isn't typed as an address. Web pages
/// aren't text fields (Chromium's `RenderWidgetHostViewCocoa`), so a page's code field still gets macOS's "Fill code …
/// From Messages".
@MainActor
public enum NativeFieldAutoFill {
  /// The type a field with none is given: AutoFill shows nothing for it.
  public static let untyped: NSTextContentType = .URL

  private static var installed = false

  /// Hooks `NSWindow.makeFirstResponder(_:)` once, before any window takes a field (launch).
  public static func install() {
    guard !installed else { return }
    installed = true
    let sel = #selector(NSWindow.makeFirstResponder(_:))
    guard let method = class_getInstanceMethod(NSWindow.self, sel) else { return }
    typealias Make = @convention(c) (NSWindow, Selector, NSResponder?) -> Bool
    let original = unsafeBitCast(method_getImplementation(method), to: Make.self)
    let block: @convention(block) (NSWindow, NSResponder?) -> Bool = { window, responder in
      // Off the main thread (AppKit's misuse, only a warning before) the field is left as it is, never a trap.
      if let responder, Thread.isMainThread { MainActor.assumeIsolated { prepare(responder) } }
      return original(window, sel, responder)
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
  }

  /// Gives `responder` the untyped type if it is a text field with none. True when it set one.
  @discardableResult
  public static func prepare(_ responder: NSResponder) -> Bool {
    guard let field = responder as? NSTextField, field.isEditable || field.isSelectable, field.contentType == nil else {
      return false
    }
    field.contentType = untyped
    return true
  }
}
