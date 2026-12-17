#import "DewScrollInput.h"

#import <objc/runtime.h>

@interface DewWindowScrollInput : NSObject {
 @public
  DewScrollInputState state;
}
@end

@implementation DewWindowScrollInput
@end

static const char kScrollInputKey = 0;

void DewNoteScrollInput(NSEvent* event) {
  NSWindow* window = event.window;
  if (!window) {
    return;
  }
  DewWindowScrollInput* input = objc_getAssociatedObject(window, &kScrollInputKey);
  if (!input) {
    input = [DewWindowScrollInput new];
    objc_setAssociatedObject(window, &kScrollInputKey, input, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  DewScrollInputState& s = input->state;
  s.lastInput = NSProcessInfo.processInfo.systemUptime;
  ++s.generation;
  const NSEventPhase phase = event.phase, momentum = event.momentumPhase;
  if (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) {
    s.gestureActive = YES;
  }
  if (phase & (NSEventPhaseEnded | NSEventPhaseCancelled)) {
    s.gestureActive = NO;
  }
  if (momentum & NSEventPhaseBegan) {
    s.momentumActive = YES;
    s.gestureActive = NO;  // momentum follows the fingers lifting
  }
  if (momentum & (NSEventPhaseEnded | NSEventPhaseCancelled)) {
    s.momentumActive = NO;
  }
}

DewScrollInputState DewScrollInputForWindow(NSWindow* window) {
  DewWindowScrollInput* input = window ? objc_getAssociatedObject(window, &kScrollInputKey) : nil;
  return input ? input->state : DewScrollInputState{0, NO, NO, 0};
}
