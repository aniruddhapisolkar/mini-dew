// The message pump's one timer with the bound that follows activity (DewMessagePump.mm): Chromium's deadline and the
// fallback (DewPumpBound.h) on one CFRunLoopTimer, set again only when the earlier of them moves. Header-only, so the
// engine's unit tests run this same code on a real run loop: across threads, in a nested run-loop mode and at rest
// (Tests/DewEngineTests/PumpBoundTests.mm).
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>

#include <algorithm>
#include <cstdint>
#include <cstdlib>

#include "DewPumpBound.h"

namespace dew {

// The pump's clock (ms): mach_absolute_time, the clock of Chromium's TimeTicks on macOS.
inline double PumpClockMs() {
  static const double scale = [] {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return (double)tb.numer / tb.denom / 1e6;
  }();
  return mach_absolute_time() * scale;
}

// Main thread only, except ScheduleChromium. The CFRunLoopTimer is the caller's (in common modes, with a long
// interval so it stays valid after firing); its handler calls Fired, then runs a turn that calls TakeDueChromium at its
// start and ArmFallback at its end.
class PumpTimer {
 public:
  void Install(CFRunLoopRef loop, CFRunLoopTimerRef timer, int64_t rest_bound_ms) {
    loop_ = loop;
    timer_ = timer;
    rest_bound_ms_ = rest_bound_ms;
  }

  // The pump's install: the rest bound from DEW_PUMP_BOUND_REST (PumpRestBoundMs).
  void InstallForPump(CFRunLoopRef loop, CFRunLoopTimerRef timer) {
    InstallForPump(loop, timer, false);
  }

  void InstallForPump(CFRunLoopRef loop, CFRunLoopTimerRef timer, bool has_patch_0022) {
    Install(loop, timer, PumpRestBoundMs(getenv(kPumpRestBoundEnv), has_patch_0022));
  }

  int64_t rest_bound_ms() const { return rest_bound_ms_; }
  const PumpDeadlines& deadlines() const { return d_; }

  // Chromium asked, at `asked_ms` on any thread, for its work in `delay_ms` (> 0): its deadline counts from then, so it
  // fires no later than asked even when the main thread takes the request late. From another thread it reaches the
  // main thread through a block in common modes (a nested tracking loop runs it too).
  void ScheduleChromium(double asked_ms, int64_t delay_ms) {
    ScheduleChromiumMs(asked_ms, static_cast<double>(delay_ms));
  }

  // Microsecond-precision variant (CEF patch 0044): `delay_ms` may be fractional (> 0).
  void ScheduleChromiumMs(double asked_ms, double delay_ms) {
    if (pthread_main_np()) {
      ArmChromiumOnMain(asked_ms, delay_ms);
      return;
    }
    PumpTimer* self = this;
    CFRunLoopPerformBlock(loop_, kCFRunLoopCommonModes, ^{
      self->ArmChromiumOnMain(asked_ms, delay_ms);
    });
    CFRunLoopWakeUp(loop_);
  }

  // Chromium's deadline only, with no timer change (the old bound's path keeps it for the statistics).
  void NoteChromium(double asked_ms, int64_t delay_ms) { PumpArmChromium(d_, asked_ms, delay_ms); }

  // The timer fired at `now_ms`: true if for Chromium's deadline. It has moved on by its interval, so it is set for no
  // deadline now: the turn's ArmFallback sets it again even when the earlier deadline is the one it fired for (a fire
  // within the slack before Chromium's deadline leaves that deadline for the next fire).
  bool Fired(double now_ms) {
    timer_at_ = kPumpNoDeadline;
    return PumpTimerFiredForChromium(d_, now_ms);
  }

  // A turn starts at `now_ms`: true if it services Chromium's deadline (which is then cleared).
  bool TakeDueChromium(double now_ms) { return PumpTakeDueChromium(d_, now_ms); }

  // A turn ended at `now_ms`: the fallback, next to Chromium's deadline (never over it); set afresh from this turn's end
  // if it serviced Chromium's deadline (TakeDueChromium was true). `busy_bound_ms` allows an active navigation burst to
  // tighten the busy watchdog without affecting idle rest bounds.
  void ArmFallback(double now_ms, double since_activity_ms, bool last_full, bool serviced_chromium,
                   int64_t busy_bound_ms = kPumpBusyBoundMs) {
    const int64_t bound_ms = PumpIsBusy(since_activity_ms, last_full) ? busy_bound_ms : rest_bound_ms_;
    const double at = now_ms + static_cast<double>(bound_ms);
    d_.fallback = serviced_chromium ? at : std::min(d_.fallback, at);
    Rearm(now_ms);
  }

  // The pump starts running: a first fallback at the busy bound.
  void ArmStart(double now_ms) {
    d_.fallback = std::min(d_.fallback, now_ms + static_cast<double>(kPumpBusyBoundMs));
    Rearm(now_ms);
  }

 private:
  void ArmChromiumOnMain(double asked_ms, double delay_ms) {
    PumpArmChromiumMs(d_, asked_ms, delay_ms);
    Rearm(PumpClockMs());
  }

  // The timer fires at the earlier deadline, with its tolerance (PumpTimerToleranceMs). Most turns leave both deadlines
  // as they were: the timer, already set for that one, is left alone (the old bound re-armed only once per 33 ms). Set
  // again for the same deadline too when its tolerance must shrink: a fallback armed with 6 s of slack, then a
  // Chromium deadline just after it, must not let Chromium's wait up to 6 s.
  void Rearm(double now_ms) {
    const double at = std::min(d_.chromium, d_.fallback);
    if (at == timer_at_ && timer_tolerance_ms_ <= PumpTimerToleranceCapMs(d_)) {
      return;
    }
    const double delay_ms = PumpTimerDelayMs(d_, now_ms);
    if (delay_ms == kPumpNoDeadline) {
      return;
    }
    timer_at_ = at;
    timer_tolerance_ms_ = PumpTimerToleranceMs(d_, now_ms);
    // Before the fire date: the run loop arms the timer with the tolerance it has when its fire date is set.
    CFRunLoopTimerSetTolerance(timer_, timer_tolerance_ms_ / 1000.0);
    CFRunLoopTimerSetNextFireDate(timer_, CFAbsoluteTimeGetCurrent() + delay_ms / 1000.0);
  }

  CFRunLoopRef loop_ = nullptr;
  CFRunLoopTimerRef timer_ = nullptr;
  int64_t rest_bound_ms_ = kPumpBusyBoundMs;
  PumpDeadlines d_;
  double timer_at_ = kPumpNoDeadline;  // the deadline the timer is set for; none once it has fired
  double timer_tolerance_ms_ = 0;      // the tolerance it was set with
};

}  // namespace dew
