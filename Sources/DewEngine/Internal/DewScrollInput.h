// Native scroll input per window (wheel, trackpad gesture and momentum), recorded as events pass through
// -[DewEngineApplication sendEvent:]. The page's top color is only sampled once a window's scrolling has settled: a fling into
// the page's top rubber-bands, showing the page's background above it while the page already reports offset 0.
#pragma once

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
  NSTimeInterval lastInput;  // monotonic (systemUptime); 0 = none yet
  BOOL gestureActive;        // a trackpad scroll gesture began and hasn't ended
  BOOL momentumActive;       // momentum began and hasn't ended
  NSUInteger generation;     // bumped by every scroll event in the window
} DewScrollInputState;

#ifdef __cplusplus
extern "C" {
#endif
/// Called for every NSEventTypeScrollWheel event: a timestamp, a phase update, a generation bump.
void DewNoteScrollInput(NSEvent* event);
/// The window's scroll input so far (all zero for a window that never scrolled).
DewScrollInputState DewScrollInputForWindow(NSWindow* _Nullable window);
#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
