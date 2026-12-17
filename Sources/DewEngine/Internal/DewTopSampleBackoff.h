// The top-color sampler's backoff while a page's top keeps changing (DewBrowser). Header-only
// so the engine's unit tests run it without the framework.
#pragma once

#include <algorithm>

namespace dew {

// While a page's top keeps changing (topChurning), each capture that changes nothing shown doubles the wait before the
// next, from the usual second up to this; a capture that changes something, a new run of changes or a new document
// starts again at a second. A whole-page capture costs about 0.47 W on a page whose top moves all the time, most of it
// spent re-measuring a color that hasn't changed; the band then follows such a top's color change up to this many
// seconds late instead of one: a deliberate trade for the power saved.
constexpr double kTopSampleChurnBackoffMax = 8;

// The wait before the next capture, after one: changed nothing shown while the top still churns → doubled (from a
// second, at most kTopSampleChurnBackoffMax); changed something, or the top is still → a second. A capture thrown out
// for its geometry (not accepted) that changed nothing leaves the wait as it was.
inline double NextTopChurnInterval(double current, bool accepted, bool shownChanged, bool churning) {
  if (!accepted && !shownChanged) {
    return current;
  }
  if (!shownChanged && churning) {
    return std::min(kTopSampleChurnBackoffMax, std::max(1.0, current) * 2);
  }
  return 1.0;
}

// Whether a dynamic top should arm the 5 s periodic verification refresh. Static reusable tops are already
// invalidated by kColorObserver; actively playing video pages must not run repeating 5 s surface copies while
// playback runs (every new video frame looks like a changed top and re-arms forever, burning GPU and RAM).
// Navigation, scroll, theme change, and pausing video still sample as normal.
inline bool ShouldArmPeriodicTopSampleRefresh(bool acceptedReusable, bool hasVideo, size_t unchangedCount,
                                              size_t maxUnchanged) {
  return !acceptedReusable && !hasVideo && unchangedCount < maxUnchanged;
}

// Action when active video playback stops (pause/end) on a visible dynamic-top page:
// - none: nothing to do (no periodic refresh was held back during playback, not sampled yet, static reusable top,
//   already wanted, or not visible)
// - sampleSoon: previous sample is at least `dynamicRefreshInterval` old, so refresh shortly after pause
// - armRefresh: previous sample is recent, so resume the normal periodic verification timer
enum class TopSampleVideoResumeAction {
  kNone,
  kSampleSoon,
  kArmRefresh,
};

inline TopSampleVideoResumeAction VideoPauseTopSampleAction(bool heldForVideo, bool topEdgeSampled,
                                                            bool acceptedReusable, bool topSampleWanted, bool active,
                                                            bool ghostVisible, double ageSinceAccepted,
                                                            double dynamicRefreshInterval) {
  if (!heldForVideo || !topEdgeSampled || acceptedReusable || topSampleWanted || !active || !ghostVisible) {
    return TopSampleVideoResumeAction::kNone;
  }
  return ageSinceAccepted >= dynamicRefreshInterval ? TopSampleVideoResumeAction::kSampleSoon
                                                    : TopSampleVideoResumeAction::kArmRefresh;
}

}  // namespace dew
