// The main-thread freeze recorder's input side (DewMainFreeze.mm), for -[DewEngineApplication sendEvent:]: how late each key
// press, click, scroll and gesture reached the main thread, which ones waited for a freeze, and what the main thread was
// handling when a freeze was seen. Kinds and times only: never which key or where.
#pragma once

#import <Cocoa/Cocoa.h>

/// Main thread, before dispatching `event`: a clock read and a few relaxed stores. Returns what to pass to the end.
int DewMainFreezeEventBegin(NSEvent* event);
/// Main thread, after dispatching it.
void DewMainFreezeEventEnd(int previous);
