// Freeze heartbeat: the records the pump writes and the watchdog that reads them (design in DewPumpWatch.h).
//
// Main-thread cost: per turn, a few atomic stores (the active-turn record); per run-loop entry and exit, a counter, the
// current mode and, for nested or non-default loops only, a ring-buffer slot; per browser-pipe write, two clock reads
// and a slot. The watchdog wakes once a second on its own queue and reads atomics; only past the threshold does it
// suspend the main thread for a few microseconds per stack sample (registers and the frame chain, read into a fixed
// buffer: nothing that allocates or locks runs while it is suspended).
#import "DewInternal.h"
#import "DewPumpWatch.h"

#include <mach/mach_time.h>
#include <os/lock.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <map>
#include <memory>
#include <set>

namespace dew {
namespace {

using pumpwatch::Turn;

pumpwatch::ActiveTurn g_turn;
pumpwatch::Ring<32> g_ring;
uint64_t g_turn_seq = 0;         // main thread only
uint64_t g_last_turn_end_ns = 0; // main thread only

std::atomic<uint64_t> g_loop_wakes{0};
std::atomic<uint64_t> g_deferred{0};
std::atomic<int> g_depth{0};
std::atomic<int> g_modes[pumpwatch::kMaxDepth];

std::atomic<bool> g_pipe_writing{false};
pumpwatch::Name g_pipe_method;
std::atomic<uint64_t> g_pipe_bytes{0};
std::atomic<uint64_t> g_pipe_start_ns{0};
std::atomic<uint64_t> g_pipe_seq{0};  // one per write
std::atomic<uint64_t> g_long_pipe_writes{0};  // writes that took past the threshold
std::atomic<bool> g_has_last_write{false};
pumpwatch::Name g_last_write_method;
std::atomic<uint64_t> g_last_write_bytes{0};
std::atomic<uint64_t> g_last_write_took_ns{0};
std::atomic<uint64_t> g_last_write_end_ns{0};

// Every turn that has ended (the main-thread freeze recorder counts the ones that end during a freeze).
std::atomic<uint64_t> g_turns_ended{0};
// Turns that ran past the threshold, counted when they end (exact; the watchdog can miss one shorter than its period).
std::atomic<uint64_t> g_long_turns{0};
std::atomic<uint64_t> g_longest_ns{0};
// The watchdog's reports.
std::atomic<uint32_t> g_reports{0};
std::atomic<uint64_t> g_last_report_turn{0};
std::atomic<double> g_last_report_at{0};  // CFAbsoluteTime
std::atomic<uint64_t> g_ticks{0};

constexpr uint64_t kThresholdNs = 2 * pumpwatch::kNsPerSecond;
constexpr int kSamples = 3;
constexpr useconds_t kSampleGapUs = 100000;
constexpr int kMaxFrames = 48;

CFRunLoopRef g_main_loop = nullptr;
CFRunLoopObserverRef g_loop_observer = nullptr;
pumpwatch::Images g_images;  // filled at install, read-only after
std::string g_log_path;       // dew-engine.log, read when the watchdog starts
thread_act_t g_main_thread = MACH_PORT_NULL;
uintptr_t g_stack_top = 0;
dispatch_queue_t g_queue = nullptr;
os_unfair_lock g_timer_lock = OS_UNFAIR_LOCK_INIT;
dispatch_source_t g_timer = nullptr;  // guarded by g_timer_lock
pumpwatch::Watch* g_watch = nullptr;  // used on g_queue only
bool g_started = false;               // main thread only
std::atomic<bool> g_watch_running{false};
std::atomic<bool> g_timer_armed{false};

uint64_t TicksToNs(uint64_t ticks) {
  static const double scale = [] {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return (double)tb.numer / tb.denom;
  }();
  return (uint64_t)(ticks * scale);
}

uint64_t NowNs() {
  return TicksToNs(mach_absolute_time());
}

int ModeIndex(CFStringRef mode) {
  if (!mode) {
    return 0;
  }
  if (mode == kCFRunLoopDefaultMode || CFEqual(mode, kCFRunLoopDefaultMode)) {
    return 1;
  }
  if (CFEqual(mode, (__bridge CFStringRef)NSEventTrackingRunLoopMode)) {
    return 2;
  }
  if (CFEqual(mode, (__bridge CFStringRef)NSModalPanelRunLoopMode)) {
    return 3;
  }
  if (CFEqual(mode, kCFRunLoopCommonModes)) {
    return 4;
  }
  return 0;
}

void DisarmTimerIfIdle();

void OnLoopActivity(CFRunLoopActivity activity) {
  MainFreezeCheckpoint(activity);  // first: its clock read is the checkpoint's time
  if (activity == kCFRunLoopBeforeTimers) {
    return;  // the freeze recorder's only
  }
  if (activity == kCFRunLoopBeforeWaiting) {
    if (g_timer_armed.load(std::memory_order_relaxed) &&
        g_last_turn_end_ns > 0 && NowNs() - g_last_turn_end_ns > 50 * NSEC_PER_MSEC &&
        g_turn.Read().id == 0 && !g_pipe_writing.load(std::memory_order_acquire)) {
      DisarmTimerIfIdle();
    }
    return;
  }
  if (activity == kCFRunLoopAfterWaiting) {
    g_loop_wakes.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  if (activity == kCFRunLoopEntry) {
    CFStringRef current = CFRunLoopCopyCurrentMode(g_main_loop);
    const int mode = ModeIndex(current);
    if (current) {
      CFRelease(current);
    }
    const int depth = g_depth.load(std::memory_order_relaxed);
    if (depth < pumpwatch::kMaxDepth) {
      g_modes[depth].store(mode, std::memory_order_relaxed);
    }
    g_depth.store(depth + 1, std::memory_order_relaxed);
    if (depth + 1 > 1 || mode != 1) {  // the outer default-mode loop comes and goes with every event: not kept
      g_ring.Add(pumpwatch::kEventLoopEntry, NowNs(), depth + 1, mode, 0, 0, nullptr, 0);
    }
  } else if (activity == kCFRunLoopExit) {
    const int depth = std::max(0, g_depth.load(std::memory_order_relaxed) - 1);
    const int mode = depth < pumpwatch::kMaxDepth ? g_modes[depth].load(std::memory_order_relaxed) : 0;
    g_depth.store(depth, std::memory_order_relaxed);
    if (depth > 0 || mode != 1) {
      g_ring.Add(pumpwatch::kEventLoopExit, NowNs(), depth, mode, 0, 0, nullptr, 0);
    }
  }
}

// The turn running now, or a browser-pipe write blocking the main thread outside any turn.
Turn ReadTurn() {
  const Turn t = g_turn.Read();
  if (t.id || !g_pipe_writing.load()) {
    return t;
  }
  Turn w;
  const uint64_t seq = g_pipe_seq.load();
  w.id = pumpwatch::kOutsideTurn | seq;
  w.start_ns = g_pipe_start_ns.load();
  w.wake = "a browser-pipe write";
  w.loop_wakes_at_start = g_loop_wakes.load();
  w.deferred_at_start = g_deferred.load();
  if (!g_pipe_writing.load() || g_pipe_seq.load() != seq || g_turn.Read().id) {
    return Turn{};  // it changed meanwhile: not stuck
  }
  return w;
}

bool StillRunning(const Turn& t) {
  if (t.id & pumpwatch::kOutsideTurn) {
    return g_pipe_writing.load() && (pumpwatch::kOutsideTurn | g_pipe_seq.load()) == t.id;
  }
  return g_turn.Read().id == t.id;
}

// Symbol names for the sampled addresses, from dladdr on a thread of its own, waited for at most a second: dladdr can
// wait for dyld's lock, which the stuck main thread may hold. Then the report goes out with image offsets only (and a
// lookup still stuck from an earlier report isn't joined by another). The lookup runs at user-initiated QoS: at utility
// it waited behind the Mac's other work, so on a busy Mac (load 30 to 100 on an 8-core M1) a 400 ms freeze of a main
// thread asleep in usleep, holding no dyld lock, missed the second and went out unnamed.
std::atomic<bool> g_symbolizing{false};
// What the lookups took: each one's length is stored when it ends, after its wait too (`mainFreezes`' `symbolLookups`).
std::atomic<uint64_t> g_lookups{0};       // started
std::atomic<uint64_t> g_lookup_misses{0};  // not done within the second
std::atomic<uint64_t> g_lookup_busy{0};    // not started: one from an earlier report still running
std::atomic<uint64_t> g_lookup_last_ns{0};
std::atomic<uint64_t> g_lookup_longest_ns{0};

std::map<uintptr_t, std::string> SymbolNamesBounded(const std::vector<std::vector<uintptr_t>>& samples, bool* missing) {
  struct Lookup {
    std::vector<std::pair<uintptr_t, bool>> pcs;  // address, is a return address
    std::map<uintptr_t, std::string> names;
  };
  auto lookup = std::make_shared<Lookup>();
  // Each address once (a long freeze's 160 samples repeat most of their frames): the first sight decides whether it is
  // a return address, as the names map keeps the first name for an address.
  std::set<uintptr_t> seen;
  for (const auto& pcs : samples) {
    for (size_t f = 0; f < pcs.size(); ++f) {
      if (seen.insert(pcs[f]).second) {
        lookup->pcs.emplace_back(pcs[f], f > 0);  // all but the pc are return addresses (the link register too)
      }
    }
  }
  if (lookup->pcs.empty()) {
    return {};
  }
  if (g_symbolizing.exchange(true)) {
    g_lookup_busy.fetch_add(1);
    *missing = true;
    return {};
  }
  g_lookups.fetch_add(1);
  const uint64_t asked = NowNs();
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    for (const auto& [pc, ret] : lookup->pcs) {
      lookup->names.emplace(pc, pumpwatch::SymbolName(pc, ret));
    }
    const uint64_t took = NowNs() - asked;
    g_lookup_last_ns.store(took);
    uint64_t longest = g_lookup_longest_ns.load();
    while (took > longest && !g_lookup_longest_ns.compare_exchange_weak(longest, took)) {
    }
    g_symbolizing.store(false);
    dispatch_semaphore_signal(done);
  });
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0) {
    g_lookup_misses.fetch_add(1);
    *missing = true;
    return {};
  }
  return lookup->names;
}

pumpwatch::Snapshot TakeSnapshot(const Turn& t, uint64_t now_ns) {
  pumpwatch::Snapshot s;
  s.turn = t;
  s.now_ns = now_ns;
  s.in_work = PumpInWork();
  s.nested_pump_waiting = PumpReentered();
  s.deferred_since_start = g_deferred.load() - t.deferred_at_start;
  s.loop_wakes_since_start = g_loop_wakes.load() - t.loop_wakes_at_start;
  s.depth = g_depth.load();
  for (int i = 0; i < std::min(s.depth, pumpwatch::kMaxDepth); ++i) {
    s.modes.push_back(g_modes[i].load());
  }
  s.pipe_writing = g_pipe_writing.load();
  if (s.pipe_writing) {
    s.pipe_method = g_pipe_method.Get();
    s.pipe_bytes = g_pipe_bytes.load();
    const uint64_t started = g_pipe_start_ns.load();
    s.pipe_write_running_ns = now_ns > started ? now_ns - started : 0;
  }
  s.has_last_write = g_has_last_write.load();
  if (s.has_last_write) {
    s.last_write_method = g_last_write_method.Get();
    s.last_write_bytes = g_last_write_bytes.load();
    s.last_write_took_ns = g_last_write_took_ns.load();
    const uint64_t ended = g_last_write_end_ns.load();
    s.last_write_ago_ns = now_ns > ended ? now_ns - ended : 0;
  }
  s.recent = g_ring.Snapshot();
  // Samples of this turn only: one that started or ended outside it is dropped, and the report says the turn ended.
  std::vector<std::vector<uintptr_t>> raw;
  for (int i = 0; i < kSamples; ++i) {
    if (i > 0) {
      usleep(kSampleGapUs);
    }
    if (!StillRunning(t)) {
      s.turn_ended = true;
      break;
    }
    // At the highest QoS while the main thread is suspended, so a busy Mac doesn't preempt the sampler then.
    uintptr_t pcs[kMaxFrames];
    uintptr_t* out = pcs;
    __block int n = 0;
    dispatch_block_t sample = dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS,
                                                                   QOS_CLASS_USER_INTERACTIVE, 0, ^{
      n = pumpwatch::SampleThread(g_main_thread, g_stack_top, out, kMaxFrames);
    });
    sample();
    if (!StillRunning(t)) {
      s.turn_ended = true;
      break;
    }
    if (n > 0) {
      raw.emplace_back(pcs, pcs + n);
    }
  }
  const std::map<uintptr_t, std::string> names = SymbolNamesBounded(raw, &s.symbols_missing);
  for (const auto& pcs : raw) {
    std::vector<std::string> frames;
    for (size_t f = 0; f < pcs.size(); ++f) {
      std::string text = pumpwatch::FrameText(pcs[f], g_images);
      auto it = names.find(pcs[f]);
      if (it != names.end() && !it->second.empty()) {
        text += " " + it->second;
      }
      frames.push_back(text + (f == 1 ? " (link register)" : ""));
    }
    s.samples.push_back(std::move(frames));
  }
  return s;
}

constexpr uint64_t kWatchdogPeriodNs = 2 * NSEC_PER_SEC;
constexpr uint64_t kWatchdogLeewayNs = NSEC_PER_SEC / 2;

void ArmTimerLocked() {
  if (!g_timer) {
    g_timer_armed.store(false, std::memory_order_release);
    return;
  }
  dispatch_source_set_timer(g_timer, dispatch_time(DISPATCH_TIME_NOW, kWatchdogPeriodNs), kWatchdogPeriodNs,
                            kWatchdogLeewayNs);
}

void StartTimerOnQueue() {
  dispatch_source_t old_timer = nullptr;
  dispatch_source_t new_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_queue);
  dispatch_source_set_timer(new_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
  dispatch_source_set_event_handler(new_timer, ^{
    g_ticks.fetch_add(1, std::memory_order_relaxed);
    g_watch->Tick();
    // Self-disarm on the first idle tick (2 s after the last turn) so idle tabs pay zero watchdog wakeups while still
    // catching every >= 2 s main-thread freeze within 2–4 s.
    const bool busy = g_turn.Read().id != 0 || g_pipe_writing.load(std::memory_order_acquire);
    if (busy) {
      return;
    }
    os_unfair_lock_lock(&g_timer_lock);
    if (g_timer) {
      g_timer_armed.store(false, std::memory_order_seq_cst);
      dispatch_source_set_timer(g_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
      std::atomic_thread_fence(std::memory_order_seq_cst);
      if (g_turn.Read().id != 0 || g_pipe_writing.load(std::memory_order_seq_cst)) {
        if (!g_timer_armed.exchange(true, std::memory_order_acq_rel)) {
          ArmTimerLocked();
        }
      }
    }
    os_unfair_lock_unlock(&g_timer_lock);
  });
  dispatch_resume(new_timer);
  os_unfair_lock_lock(&g_timer_lock);
  old_timer = g_timer;
  g_timer = new_timer;
  g_timer_armed.store(true, std::memory_order_release);
  ArmTimerLocked();
  os_unfair_lock_unlock(&g_timer_lock);
  if (old_timer) {
    dispatch_source_cancel(old_timer);
  }
}

void DisarmTimerIfIdle() {
  os_unfair_lock_lock(&g_timer_lock);
  if (g_timer && g_timer_armed.load(std::memory_order_relaxed) &&
      g_turn.Read().id == 0 && !g_pipe_writing.load(std::memory_order_seq_cst)) {
    g_timer_armed.store(false, std::memory_order_seq_cst);
    dispatch_source_set_timer(g_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    std::atomic_thread_fence(std::memory_order_seq_cst);
    if (g_watch_running.load(std::memory_order_relaxed) &&
        (g_turn.Read().id != 0 || g_pipe_writing.load(std::memory_order_seq_cst))) {
      if (!g_timer_armed.exchange(true, std::memory_order_acq_rel)) {
        ArmTimerLocked();
      }
    }
  }
  os_unfair_lock_unlock(&g_timer_lock);
}

void EnsureTimerArmed() {
  if (!g_watch_running.load(std::memory_order_acquire)) {
    return;
  }
  if (g_timer_armed.load(std::memory_order_seq_cst)) {
    return;
  }
  // Arm the timer source directly under g_timer_lock instead of dispatch_async(g_queue):
  // avoids waking a GCD worker thread on every sporadic idle pump turn.
  os_unfair_lock_lock(&g_timer_lock);
  if (g_watch_running.load(std::memory_order_relaxed) && g_timer && !g_timer_armed.load(std::memory_order_relaxed)) {
    g_timer_armed.store(true, std::memory_order_release);
    ArmTimerLocked();
  }
  os_unfair_lock_unlock(&g_timer_lock);
}

}  // namespace

void PumpWatchInstall(CFRunLoopRef main_loop) {
  if (g_loop_observer) {
    return;
  }
  g_main_loop = main_loop;
  g_main_thread = pthread_mach_thread_np(pthread_self());
  g_stack_top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
  MainFreezeInstall(main_loop);
  g_loop_observer = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault,
      kCFRunLoopEntry | kCFRunLoopExit | kCFRunLoopBeforeTimers | kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting,
      true, LONG_MIN,
      ^(CFRunLoopObserverRef, CFRunLoopActivity activity) {
        OnLoopActivity(activity);
      });
  CFRunLoopAddObserver(main_loop, g_loop_observer, kCFRunLoopCommonModes);
}

void PumpWatchStart() {
  MainFreezeStart();
  if (g_started) {
    return;
  }
  g_started = true;
  if (!g_queue) {
    g_queue = dispatch_queue_create("DewEngine.PumpWatch",
                                    dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  }
  if (!g_watch) {
    g_watch = new pumpwatch::Watch();
    g_watch->detector.threshold_ns = kThresholdNs;
    g_watch->now = [] { return NowNs(); };
    g_watch->read_turn = [] { return ReadTurn(); };
    g_watch->snapshot = [](const Turn& t, uint64_t now_ns) {
      // Before the samples (they take 0.2 s): a turn that ends meanwhile still says it has this report.
      g_last_report_turn.store(t.id);
      g_reports.store(g_watch->detector.reports());
      g_last_report_at.store(CFAbsoluteTimeGetCurrent());
      return TakeSnapshot(t, now_ns);
    };
    g_log_path = LogPath();
    g_watch->write = [](const std::vector<std::string>& lines, uint32_t, const Turn&) {
      LogLinesBounded(lines, g_log_path);
    };
  }
  g_timer_armed.store(true, std::memory_order_release);
  g_watch_running.store(true, std::memory_order_release);
  dispatch_async(g_queue, ^{
    static bool g_images_loaded = false;
    if (!g_images_loaded) {
      g_images.LoadFromDyld();
      g_images_loaded = true;
    }
    StartTimerOnQueue();
  });
}

void PumpWatchStop() {
  MainFreezeStop();
  if (!g_started) {
    return;
  }
  g_started = false;
  g_watch_running.store(false, std::memory_order_release);
  if (g_queue) {
    dispatch_async(g_queue, ^{
      dispatch_source_t old_timer = nullptr;
      os_unfair_lock_lock(&g_timer_lock);
      g_timer_armed.store(false, std::memory_order_release);
      old_timer = g_timer;
      g_timer = nullptr;  // g_watch stays: a tick already running may still use it
      os_unfair_lock_unlock(&g_timer_lock);
      if (old_timer) {
        dispatch_source_cancel(old_timer);
      }
    });
  }
}

void PumpWatchTurnBegin(uint64_t start_ticks, const char* wake) {
  Turn t;
  t.id = ++g_turn_seq;
  t.start_ns = TicksToNs(start_ticks);
  t.wake = wake;
  t.loop_wakes_at_start = g_loop_wakes.load(std::memory_order_relaxed);
  t.deferred_at_start = g_deferred.load(std::memory_order_relaxed);
  g_turn.Begin(t);
  EnsureTimerArmed();
}

void PumpWatchTurnEnd(uint64_t start_ticks, uint64_t end_ticks) {
  g_turn.End();
  g_turns_ended.store(g_turns_ended.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);  // main thread only
  const uint64_t start_ns = TicksToNs(start_ticks);
  const uint64_t end_ns = TicksToNs(end_ticks);
  const uint64_t idle_gap_ns = (g_last_turn_end_ns && start_ns > g_last_turn_end_ns) ? (start_ns - g_last_turn_end_ns) : 0;
  g_last_turn_end_ns = end_ns;
  // Disarm the 2 s watchdog immediately after a sporadic idle turn (> 100 ms idle gap since the previous turn) so
  // low-rate background activity doesn't wake DewEngine.PumpWatch 2 s later just to disarm itself. Hot bursts keep
  // the timer armed with zero per-turn lock overhead; a hung turn never reaches TurnEnd, preserving 2 s freeze detection.
  if (idle_gap_ns > 100 * NSEC_PER_MSEC && !g_pipe_writing.load(std::memory_order_acquire) &&
      g_timer_armed.load(std::memory_order_relaxed)) {
    DisarmTimerIfIdle();
  }
  const uint64_t ns = TicksToNs(end_ticks - start_ticks);
  if (ns < kThresholdNs) {
    return;
  }
  // Rare (a turn of 2 s or more), so it's fine to write the log line from here.
  g_long_turns.fetch_add(1);
  if (ns > g_longest_ns.load()) {
    g_longest_ns.store(ns);
  }
  const bool reported = g_last_report_turn.load() == g_turn_seq;
  Log("pump: turn %llu took %.1f s (%s)", (unsigned long long)g_turn_seq, pumpwatch::Seconds(ns),
      reported ? pumpwatch::Format("freeze report #%u above", g_reports.load()).c_str() : "no freeze report");
}

void PumpWatchNoteDeferred() {
  g_deferred.fetch_add(1, std::memory_order_relaxed);
}

void PumpWatchPipeWriteBegin(const std::string& method, size_t bytes) {
  g_pipe_method.Set(method.data(), method.size());
  g_pipe_bytes.store(bytes, std::memory_order_relaxed);
  g_pipe_start_ns.store(NowNs(), std::memory_order_relaxed);
  g_pipe_seq.fetch_add(1);
  g_pipe_writing.store(true);
  EnsureTimerArmed();
}

void PumpWatchPipeWriteEnd(const std::string& method, size_t bytes) {
  const uint64_t end = NowNs();
  const uint64_t took = end - g_pipe_start_ns.load(std::memory_order_relaxed);
  g_pipe_writing.store(false);
  g_last_write_method.Set(method.data(), method.size());
  g_last_write_bytes.store(bytes, std::memory_order_relaxed);
  g_last_write_took_ns.store(took, std::memory_order_relaxed);
  g_last_write_end_ns.store(end, std::memory_order_relaxed);
  g_has_last_write.store(true);
  g_ring.Add(pumpwatch::kEventPipeWrite, end, 0, 0, bytes, took, method.data(), method.size());
  if (took >= kThresholdNs) {  // rare: fine to log from here
    g_long_pipe_writes.fetch_add(1);
    Log("browser pipe: writing %s (%zu bytes) took %.1f s", method.c_str(), bytes, pumpwatch::Seconds(took));
  }
}

std::map<uintptr_t, std::string> PumpWatchSymbolNames(const std::vector<std::vector<uintptr_t>>& samples,
                                                      bool* missing) {
  return SymbolNamesBounded(samples, missing);
}

NSDictionary* PumpWatchSymbolLookups() {
  return @{
    @"count" : @(g_lookups.load()),
    @"missed" : @(g_lookup_misses.load()),
    @"busy" : @(g_lookup_busy.load()),
    @"lastMs" : @(pumpwatch::Millis(g_lookup_last_ns.load())),
    @"longestMs" : @(pumpwatch::Millis(g_lookup_longest_ns.load())),
  };
}

const pumpwatch::Images& PumpWatchImages() {
  return g_images;
}

thread_act_t PumpWatchMainThread() {
  return g_main_thread;
}

uintptr_t PumpWatchMainStackTop() {
  return g_stack_top;
}

bool PumpWatchCurrentTurn(uint64_t* start_ns, const char** wake) {
  const Turn t = g_turn.Read();
  if (!t.id) {
    return false;
  }
  *start_ns = t.start_ns;
  *wake = t.wake;
  return true;
}

uint64_t PumpWatchTurnsEnded() {
  return g_turns_ended.load(std::memory_order_relaxed);
}

std::string PumpWatchLoopModes() {
  const int depth = g_depth.load();
  std::string out = pumpwatch::Format("depth %d", depth);
  for (int i = 0; i < std::min(depth, pumpwatch::kMaxDepth); ++i) {
    out += std::string(i ? " > " : ": ") + pumpwatch::ModeName(g_modes[i].load());
  }
  return out;
}

NSDictionary* PumpWatchStats() {
  NSMutableDictionary* d = [@{
    @"thresholdMs" : @(kThresholdNs / pumpwatch::kNsPerMs),
    @"longTurns" : @(g_long_turns.load()),
    @"longestTurnMs" : @(pumpwatch::Millis(g_longest_ns.load())),
    @"longPipeWrites" : @(g_long_pipe_writes.load()),
    @"reports" : @(g_reports.load()),
    @"watchdogTicks" : @(g_ticks.load()),
  } mutableCopy];
  if (g_reports.load()) {
    d[@"lastReport"] = @{
      @"number" : @(g_reports.load()),
      @"turn" : @(g_last_report_turn.load() & pumpwatch::kOutsideTurn ? 0 : g_last_report_turn.load()),
      @"pipeWrite" : @((g_last_report_turn.load() & pumpwatch::kOutsideTurn) != 0),  // a write blocking outside a turn
      @"at" : [NSDate dateWithTimeIntervalSinceReferenceDate:g_last_report_at.load()],
      @"log" : [NSString stringWithUTF8String:LogPath().c_str()] ?: @"",
    };
  }
  return d;
}

}  // namespace dew
