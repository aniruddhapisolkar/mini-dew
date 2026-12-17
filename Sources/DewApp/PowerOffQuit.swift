import AppKit
import Carbon
import OSLog

/// The quit macOS sends each app as it logs out, restarts or shuts down: loginwindow's quit Apple event, with the reason
/// in its `kAEQuitReason` attribute.
///
/// Dew's quit cancels the first request and terminates again once the engine is down
/// (`AppDelegate.shutDownThenTerminate`). AppKit answers a quit event that ends canceled with `userCanceledErr`, and
/// loginwindow then shows "“Dew” interrupted logout. To continue logging out, quit “Dew”." until Dew's process is gone
/// (measured on macOS 26.7: about 0.8 s with 4 live pages, up to the 10 s quit deadline). So that one event doesn't
/// reach AppKit's handler: Dew's own holds it (suspends it), starts the same quit, and `answerHeld()` answers it with no
/// error just before Dew terminates. Every other quit event (the Dock, scripts, one without such a reason) goes to
/// AppKit's handler as before, and ⌘Q never comes as one.
@MainActor
enum PowerOffQuit {
  nonisolated static let reasons: Set<OSType> = [OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAERestart), OSType(kAEShutDown),
                                                 OSType(kAEShowRestartDialog), OSType(kAEShowShutdownDialog)]

  /// The log out / restart / shut down reason of a quit Apple event, nil for any other event or quit.
  nonisolated static func reason(of event: NSAppleEventDescriptor?) -> OSType? {
    guard let event, event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEQuitApplication),
          let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return nil }
    // Sent as a type code; an enumeration reads the same way.
    for code in [reason.typeCodeValue, reason.enumCodeValue] where reasons.contains(code) { return code }
    return nil
  }

  /// AppKit's quit handler, which every other quit event still goes to.
  private static var appKitHandler: AEEventHandlerUPP?
  private static var appKitRefcon: UnsafeMutableRawPointer?
  /// Held quit events and their replies, by value: the Apple Event Manager keeps them until they're resumed.
  private static var held: [(event: AppleEvent, reply: AppleEvent, reason: OSType)] = []

  /// Once AppKit's handlers are in (applicationDidFinishLaunching), by the app's own delegate only.
  static func install() {
    guard appKitHandler == nil else { return }
    var handler: AEEventHandlerUPP?
    var refcon: UnsafeMutableRawPointer?
    let found = AEGetEventHandler(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), &handler, &refcon, false)
    guard found == OSErr(noErr), let handler else {
      AppDelegate.quitLog.error("quit: no quit event handler to wrap (\(found)); macOS's quit is left to AppKit")
      return
    }
    appKitHandler = handler
    appKitRefcon = refcon
    let installed = AEInstallEventHandler(AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication), quitHandler, nil, false)
    if installed != OSErr(noErr) { AppDelegate.quitLog.error("quit: couldn't install the quit event handler (\(installed))") }
  }

  private static let quitHandler: AEEventHandlerUPP = { event, reply, _ in
    // Apple events come on the main thread; the pointers cross into the main actor as addresses.
    let (eventAddress, replyAddress) = (UInt(bitPattern: event), UInt(bitPattern: reply))
    return MainActor.assumeIsolated {
      PowerOffQuit.handle(UnsafePointer(bitPattern: eventAddress), UnsafeMutablePointer(bitPattern: replyAddress))
    }
  }

  private static func handle(_ event: UnsafePointer<AppleEvent>?, _ reply: UnsafeMutablePointer<AppleEvent>?) -> OSErr {
    guard let event, let reply, let reason = reason(of: event) else { return passToAppKit(event, reply) }
    guard AESuspendTheCurrentEvent(event) == OSErr(noErr) else { return passToAppKit(event, reply) }
    held.append((event.pointee, reply.pointee, reason))
    AppDelegate.quitLog.notice("quit: macOS is \(describe(reason), privacy: .public); its quit is answered once Dew has shut down")
    // Dew's own quit, as AppKit's handler would start it.
    NSApp.terminate(nil)
    return OSErr(noErr)
  }

  private static func passToAppKit(_ event: UnsafePointer<AppleEvent>?, _ reply: UnsafeMutablePointer<AppleEvent>?) -> OSErr {
    // Whether macOS gave a reason at all (a log out's should be one of `reasons`).
    AppDelegate.quitLog.notice("quit: a quit event for AppKit, reason \(event.map(rawReason) ?? "none", privacy: .public)")
    guard let appKitHandler else { return OSErr(errAEEventNotHandled) }
    return appKitHandler(event, reply, appKitRefcon)
  }

  private static func reason(of event: UnsafePointer<AppleEvent>) -> OSType? {
    descriptor(event).flatMap { reason(of: $0) }
  }

  /// The event's `kAEQuitReason` as a four-character code, or "none".
  private static func rawReason(_ event: UnsafePointer<AppleEvent>) -> String {
    guard let attribute = descriptor(event)?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return "none" }
    let code = attribute.typeCodeValue != 0 ? attribute.typeCodeValue : attribute.enumCodeValue
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
    return bytes.allSatisfy({ (0x20...0x7e).contains($0) }) ? "'\(String(decoding: bytes, as: UTF8.self))'" : "\(code)"
  }

  private static func descriptor(_ event: UnsafePointer<AppleEvent>) -> NSAppleEventDescriptor? {
    var copy = AppleEvent()
    guard AEDuplicateDesc(event, &copy) == OSErr(noErr) else { return nil }
    return NSAppleEventDescriptor(aeDescNoCopy: &copy)   // the descriptor owns (and disposes) the copy
  }

  /// Answers every held quit with no error (just before Dew terminates, or at the quit deadline if the engine overruns),
  /// or `cancelled`: with userCanceledErr, as AppKit did, when the request didn't start Dew's quit.
  static func answerHeld(cancelled: Bool = false) {
    guard !held.isEmpty else { return }
    for var entry in held {
      // An error in the reply reads as a cancel.
      AEDeleteParam(&entry.reply, AEKeyword(keyErrorNumber))
      AEDeleteParam(&entry.reply, AEKeyword(keyErrorString))
      if cancelled {
        var error = Int32(userCanceledErr)
        AEPutParamPtr(&entry.reply, AEKeyword(keyErrorNumber), DescType(typeSInt32), &error, MemoryLayout<Int32>.size)
      }
      // kAENoDispatch: send the reply, don't handle the event again.
      let resumed = AEResumeTheCurrentEvent(&entry.event, &entry.reply, nil, nil)
      AppDelegate.quitLog.notice("quit: answered macOS's quit (\(describe(entry.reason), privacy: .public))\(cancelled ? ", canceled" : ""): \(resumed)")
    }
    held.removeAll()
  }

  nonisolated static func describe(_ reason: OSType) -> String {
    switch reason {
    case OSType(kAELogOut), OSType(kAEReallyLogOut): "logging out"
    case OSType(kAERestart), OSType(kAEShowRestartDialog): "restarting"
    default: "shutting down"
    }
  }
}
