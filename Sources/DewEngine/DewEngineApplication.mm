#import "DewEngineApplication.h"

#include <algorithm>
#include <fcntl.h>
#include <malloc/malloc.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "include/cef_application_mac.h"
#import "Internal/DewMainFreezeInput.h"
#import "Internal/DewPersonInput.h"
#import "Internal/DewPumpActivity.h"
#import "Internal/DewScrollInput.h"

@interface DewEngineApplication () <CefAppProtocol> {
  BOOL _handlingSendEvent;
}
@end

@implementation DewEngineApplication

- (BOOL)isHandlingSendEvent {
  return _handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  _handlingSendEvent = handlingSendEvent;
}

+ (void)notePumpActivityForEvent:(NSEvent*)event {
  switch (event.type) {
    case NSEventTypeAppKitDefined:
    case NSEventTypeSystemDefined:
    case NSEventTypeApplicationDefined:
    case NSEventTypePeriodic:
    case NSEventTypeMouseMoved:
    case NSEventTypeMouseEntered:
    case NSEventTypeMouseExited:
    case NSEventTypeCursorUpdate:
      break;
    default:
      DewPumpNoteActivity();  // input: the message pump keeps its 33 ms busy bound for 2 s (DewPumpBound.h)
      break;
  }
}

- (void)sendEvent:(NSEvent*)event {
  const int dispatching = DewMainFreezeEventBegin(event);  // how late it came, and what a freeze was handling
  [DewEngineApplication notePumpActivityForEvent:event];
  if (event.type == NSEventTypeScrollWheel) {
    DewNoteScrollInput(event);  // the page's top color waits for scrolling (and a rubber-band) to settle
  }
  {
    CefScopedSendingEvent sendingEventScoper;
    [super sendEvent:event];
  }
  switch (event.type) {
    case NSEventTypeLeftMouseDown:
    case NSEventTypeLeftMouseUp:
    case NSEventTypeRightMouseDown:
    case NSEventTypeRightMouseUp:
    case NSEventTypeOtherMouseDown:
    case NSEventTypeOtherMouseUp:
      // Once the page has it (a click's handler runs on mouse-up): a page that doesn't answer in time is "not responding".
      DewNotePersonInput(event);
      break;
    default:
      break;
  }
  DewMainFreezeEventEnd(dispatching);
}

// -[NSApplication terminate:] runs applicationShouldTerminate: / applicationWillTerminate: (engine shutdown ->
// CefShutdown) and exits. It must never run inside a Chromium callback (e.g. a page message handler that quits)
// nor inside a main-dispatch-queue block: with NSTerminateLater AppKit spins a nested modal run loop until
// replyToApplicationShouldTerminate:, and a nested loop cannot drain the main queue it was entered from — the
// delegate's @MainActor shutdown Task (and Chromium's teardown) would never run (measured: quit hung forever).
// So defer to a run-loop timer callout in the common modes.
- (void)terminate:(id)sender {
  static BOOL deferred = NO;
  if (!deferred && _handlingSendEvent == NO && [NSThread isMainThread]) {
    deferred = YES;
    [self performSelector:@selector(dew_terminateNow:) withObject:sender afterDelay:0 inModes:@[ NSRunLoopCommonModes ]];
    return;
  }
  [super terminate:sender];
  deferred = NO;  // termination was canceled (applicationShouldTerminate: said no)
}

- (void)dew_terminateNow:(id)sender {
  [self terminate:sender];
}

@end

static void DewPrefaultFileWorker(void* ctx) {
  const char* path = static_cast<const char*>(ctx);
  if (path) {
    const int fd = open(path, O_RDONLY);
    if (fd >= 0) {
      struct stat st {};
      if (fstat(fd, &st) == 0 && st.st_size > 0) {
        constexpr off_t kChunk = 16 * 1024 * 1024;
        for (off_t off = 0; off < st.st_size; off += kChunk) {
          struct radvisory radv = {off, static_cast<int>(std::min<off_t>(kChunk, st.st_size - off))};
          (void)fcntl(fd, F_RDADVISE, &radv);
        }
      }
      close(fd);
    }
    if (malloc_zone_t* zone = malloc_zone_from_ptr(ctx)) {
      malloc_zone_free(zone, ctx);
    }
  }
}

void DewPrefaultFileAsync(const char* path) {
  if (!path || !path[0]) {
    return;
  }
  char* copy = strdup(path);
  if (!copy) {
    return;
  }
  // Run at Utility QoS so disk F_RDADVISE prefaulting warms the page cache without preempting UI/IO/Renderer P-cores.
  dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), copy, DewPrefaultFileWorker);
}
