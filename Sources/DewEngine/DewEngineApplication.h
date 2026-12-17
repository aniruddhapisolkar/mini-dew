#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// NSApplication subclass implementing CEF's CefAppProtocol (required by Chromium on macOS).
/// The app's principal class must inherit from this.
@interface DewEngineApplication : NSApplication
/// Marks `event` as activity for the message pump's bound (DewPumpBound.h) unless it is an AppKit, system, application or
/// periodic event. `sendEvent:` does it itself; a subclass that returns before calling super calls this first.
+ (void)notePumpActivityForEvent:(NSEvent*)event;
@end

/// Activity for the message pump's bound: for 2 s after, it keeps its 33 ms busy bound (DewPumpBound.h). For what
/// doesn't pass through `-[DewEngineApplication sendEvent:]`: a dew command, a link from another app. Any thread.
FOUNDATION_EXTERN void DewPumpNoteActivity(void) NS_SWIFT_NAME(notePumpActivity());

/// Pure-C POSIX `F_RDADVISE` background read-ahead via `dispatch_async_f`, with zero Swift/ObjC/ARC heap activity
/// across `dlopen(CEF)`'s PartitionAlloc malloc-zone swap.
FOUNDATION_EXTERN void DewPrefaultFileAsync(const char* path) NS_SWIFT_NAME(prefaultFileAsync(_:));

NS_ASSUME_NONNULL_END
