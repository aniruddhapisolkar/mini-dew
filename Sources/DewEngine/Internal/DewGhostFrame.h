// Whether a page's ghost window may be given a frame (DewBrowser's syncGeometry). Header-only so
// the engine's unit tests run it without the framework.
#pragma once

#import <Foundation/Foundation.h>

#include <cmath>

namespace dew {

// AppKit throws (NSInternalInconsistencyException, which ends the app) when a window is given a frame outside the
// 32-bit integer range on any edge: -[NSWindow _reallySetFrame:] asserts the frame lies within
// {INT_MIN, INT_MIN, INT_MAX - INT_MIN, INT_MAX - INT_MIN}. A host view laid out at an infinite or NaN place is clamped
// by AppKit's view geometry to about ±1.76e13 points, which converts to such a frame.
inline bool GhostFrameIsPlaceable(NSRect frame) {
  const double values[] = {frame.origin.x, frame.origin.y, frame.size.width, frame.size.height};
  for (double v : values) {
    if (!std::isfinite(v)) {
      return false;
    }
  }
  if (frame.size.width < 0 || frame.size.height < 0) {
    return false;
  }
  constexpr double kMin = (double)INT_MIN;
  constexpr double kMax = (double)INT_MAX;
  return frame.origin.x >= kMin && frame.origin.y >= kMin && frame.origin.x + frame.size.width <= kMax &&
         frame.origin.y + frame.size.height <= kMax;
}

}  // namespace dew
