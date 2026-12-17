// A person's click into a page (seen as events pass through -[DewEngineApplication sendEvent:]): Dew's own "not
// responding" watch asks that page's renderer to answer (DewBrowser -notePersonInput).
#pragma once

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif
/// Called after every mouse-down and mouse-up event was handled: the page under the pointer, if any, notes the input.
void DewNotePersonInput(NSEvent* event);
#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
