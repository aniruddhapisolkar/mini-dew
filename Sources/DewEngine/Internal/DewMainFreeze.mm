// Main-thread freeze recorder: the observers, the watcher thread and what it reads (design in DewMainFreeze.h).
//
// Main-thread cost: per run-loop checkpoint (entry, exit, each pass, waking: the pump heartbeat's observer; going to
// sleep: one observer of its own, last of all) one clock read and a few relaxed atomic stores; per input event one clock
// read and a few more; per wake two kevent calls (arm the one-shot freeze timer on waking, cancel it going to sleep).
// Nothing allocates in user space, locks or logs there. The watcher thread blocks on the same kqueue with no timeout
// whenever the main thread sleeps: a wake shorter than the threshold costs it nothing (no thread wake, no timer of its
// own). Only a wake that lasts the threshold fires the timer; then the watcher checks at most once a threshold while
// the main thread stays awake. Only during a freeze does it suspend the main thread for a stack sample (a few
// microseconds each). DEW_NO_MAIN_FREEZE=1 leaves the recorder out (no observer, no timer, no thread), for an A/B.
#import "DewInternal.h"
#import "DewMainFreeze.h"
#import "DewMainFreezeInput.h"

#include <errno.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <string.h>
#include <sys/event.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

#include <atomic>
#include <memory>

namespace dew {
namespace {

using mainfreeze::Beats;
using mainfreeze::Watcher;

Beats g_beats;
mainfreeze::Clock g_clock;
std::atomic<bool> g_installed{false};
std::atomic<bool> g_running{false};
std::atomic<bool> g_in_front{false};
std::atomic<bool> g_reset_budget{false};
std::atomic<uint64_t> g_ticks{0};
std::atomic<uint64_t> g_parks{0};
std::atomic<uint64_t> g_recorded{0};
std::atomic<uint64_t> g_not_recorded{0};
std::atomic<uint64_t> g_nested_waits{0};
std::atomic<thread_act_t> g_watcher_port{MACH_PORT_NULL};
std::atomic<double> g_last_record_at{0};  // CFAbsoluteTime
std::atomic<double> g_last_record_ms{0};
std::atomic<double> g_installed_at{0};  // CFAbsoluteTime: the counts are from then

CFRunLoopRef g_main_loop = nullptr;
CFRunLoopObserverRef g_sleep_observer = nullptr;
// The watcher waits here: the main thread's one-shot freeze timer (kFreezeTimerIdent) and explicit wakes (kWakeIdent:
// start, a budget reset). One kqueue, so a timer that fires while the watcher is mid-check is taken by its next wait,
// and one canceled by the main thread going to sleep is gone with it (EV_DELETE drops a pending event too).
int g_kq = -1;
constexpr uintptr_t kFreezeTimerIdent = 1;
constexpr uintptr_t kWakeIdent = 2;
int64_t g_threshold_ns = 0;
// Writes each finished record (symbol names, the log line, the handler): the watcher goes back to watching at once.
dispatch_queue_t g_emit_queue = nullptr;
pthread_t g_thread = nullptr;
double g_process_start = 0;  // CFAbsoluteTime
std::string g_log_path;

os_unfair_lock g_handler_lock = OS_UNFAIR_LOCK_INIT;
void (^g_handler)(NSDictionary*) = nil;

uint64_t NowTicks() {
  return mach_absolute_time();
}

std::atomic<uint64_t> g_arm_failures{0};

// One change to the kqueue: 0, or the errno it failed with. An interrupted call is tried again, a few times at most.
int ChangeQueue(const struct kevent& ev) {
  for (int attempt = 0; attempt < 3; ++attempt) {
    if (kevent(g_kq, &ev, 1, nullptr, 0, nullptr) == 0) {
      return 0;
    }
    if (errno != EINTR) {
      return errno;
    }
  }
  return EINTR;
}

int WakeWatcher() {
  if (g_kq < 0) {
    return EBADF;
  }
  struct kevent ev;
  EV_SET(&ev, kWakeIdent, EVFILT_USER, 0, NOTE_TRIGGER, 0, nullptr);
  return ChangeQueue(ev);
}

// Main thread. Armed relative to now (after the checkpoint's clock read), so it never fires before the watcher's due
// time; NOTE_CRITICAL: little coalescing, as a freeze's check must be on time, and it only fires on a real 250 ms wake.
// Should the kernel refuse it (out of memory), the watcher is woken now instead: awake, it checks on its own timed
// waits until main sleeps (as it did before the timer), so no freeze goes unseen. One wake per failed arm, no loop.
void ArmFreezeTimer() {
  struct kevent ev;
  EV_SET(&ev, kFreezeTimerIdent, EVFILT_TIMER, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL,
         g_threshold_ns, nullptr);
  if (ChangeQueue(ev) != 0) {
    g_arm_failures.fetch_add(1, std::memory_order_relaxed);
    WakeWatcher();
  }
}

// Main thread. ENOENT when it already fired and the watcher took it (or it was never armed): nothing to cancel.
void CancelFreezeTimer() {
  struct kevent ev;
  EV_SET(&ev, kFreezeTimerIdent, EVFILT_TIMER, EV_DELETE, 0, 0, nullptr);
  ChangeQueue(ev);
}

// The watcher thread: until the freeze timer fires, a wake, or `wait_ns` (< 0: no timeout). Should the kqueue itself
// fail, it sleeps the wait instead (100 ms for a park), so the watcher polls rather than spins.
void WaitForWatcher(int64_t wait_ns) {
  struct kevent out[2];
  struct timespec timeout = {(time_t)(wait_ns / 1000000000), (long)(wait_ns % 1000000000)};
  const int n = kevent(g_kq, nullptr, 0, out, 2, wait_ns < 0 ? nullptr : &timeout);
  if (n >= 0 || errno == EINTR) {
    return;
  }
  if (wait_ns < 0) {
    timeout = {0, 100 * 1000000};
  }
  nanosleep(&timeout, nullptr);
}

mainfreeze::Clock MakeClock() {
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  mainfreeze::Clock c;
  c.ns_per_tick = (double)tb.numer / tb.denom;
  return c;
}

int CheckpointFor(CFRunLoopActivity activity) {
  switch (activity) {
    case kCFRunLoopEntry:
      return mainfreeze::kEntry;
    case kCFRunLoopExit:
      return mainfreeze::kExit;
    case kCFRunLoopBeforeTimers:
      return mainfreeze::kBeforeTimers;
    case kCFRunLoopAfterWaiting:
      return mainfreeze::kAfterWaiting;
    case kCFRunLoopBeforeWaiting:
      return mainfreeze::kBeforeWaiting;
    default:
      return mainfreeze::kNoCheckpoint;
  }
}

std::string EventName(int type) {
  switch ((NSEventType)type) {
    case NSEventTypeKeyDown:
      return "a key press";
    case NSEventTypeKeyUp:
      return "a key release";
    case NSEventTypeFlagsChanged:
      return "a modifier key";
    case NSEventTypeLeftMouseDown:
    case NSEventTypeRightMouseDown:
    case NSEventTypeOtherMouseDown:
      return "a click";
    case NSEventTypeLeftMouseUp:
    case NSEventTypeRightMouseUp:
    case NSEventTypeOtherMouseUp:
      return "a click's release";
    case NSEventTypeLeftMouseDragged:
    case NSEventTypeRightMouseDragged:
    case NSEventTypeOtherMouseDragged:
      return "a drag";
    case NSEventTypeMouseMoved:
      return "a pointer move";
    case NSEventTypeMouseEntered:
    case NSEventTypeMouseExited:
    case NSEventTypeCursorUpdate:
      return "a pointer tracking event";
    case NSEventTypeScrollWheel:
      return "a scroll";
    case NSEventTypeSwipe:
    case NSEventTypeMagnify:
    case NSEventTypeRotate:
    case NSEventTypeSmartMagnify:
    case NSEventTypeGesture:
    case NSEventTypeBeginGesture:
    case NSEventTypeEndGesture:
    case NSEventTypePressure:
      return "a trackpad gesture";
    case NSEventTypeAppKitDefined:
      return "an AppKit event";
    case NSEventTypeSystemDefined:
      return "a system event";
    case NSEventTypeApplicationDefined:
      return "an application event";
    default:
      return pumpwatch::Format("an event of type %d", type);
  }
}

uint64_t ThreadCPUNs(thread_act_t thread, bool* running) {
  thread_basic_info_data_t info;
  mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
  if (thread == MACH_PORT_NULL || thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&info, &count) != KERN_SUCCESS) {
    return 0;
  }
  if (running) {
    *running = info.run_state == TH_STATE_RUNNING;
  }
  return (uint64_t)(info.user_time.seconds + info.system_time.seconds) * 1000000000ULL +
         (uint64_t)(info.user_time.microseconds + info.system_time.microseconds) * 1000ULL;
}

uint64_t ProcessCPUNs() {
  rusage ru = {};
  getrusage(RUSAGE_SELF, &ru);
  return (uint64_t)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1000000000ULL +
         (uint64_t)(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) * 1000ULL;
}

void FillContext(mainfreeze::Context* c, bool end) {
  c->in_front = g_in_front.load(std::memory_order_relaxed);
  uint64_t start_ns = 0;
  const char* wake = "";
  c->turn_running = PumpWatchCurrentTurn(&start_ns, &wake);
  if (c->turn_running) {
    c->turn_wake = wake ? wake : "";
    const uint64_t now_ns = (uint64_t)((double)NowTicks() * g_clock.ns_per_tick);
    c->turn_age = now_ns > start_ns ? (uint64_t)((double)(now_ns - start_ns) / g_clock.ns_per_tick) : 0;
  }
  c->turns_ended = PumpWatchTurnsEnded();
  c->loop = PumpWatchLoopModes();
  c->main_cpu_ns = ThreadCPUNs(PumpWatchMainThread(), nullptr);
  c->dew_cpu_ns = ProcessCPUNs();
  if (!end) {
    return;
  }
  double load[1] = {0};
  if (getloadavg(load, 1) == 1) {
    c->load = load[0];
  }
  c->cores = (int)sysconf(_SC_NPROCESSORS_ONLN);
  int32_t level = 1;
  size_t size = sizeof(level);
  if (sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nullptr, 0) == 0) {
    c->pressure = level;
  }
  NSProcessInfo* info = NSProcessInfo.processInfo;
  c->thermal = (int)info.thermalState;
  c->low_power = info.isLowPowerModeEnabled;
  task_vm_info_data_t vm;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS) {
    c->footprint = vm.phys_footprint;
  }
  c->uptime_s = g_process_start ? CFAbsoluteTimeGetCurrent() - g_process_start : 0;
}

// One sample at the highest QoS while the main thread is suspended (as the pump heartbeat's), then its run state.
bool TakeSample(mainfreeze::Sample* s) {
  const thread_act_t main = PumpWatchMainThread();
  const uintptr_t top = PumpWatchMainStackTop();
  uintptr_t* pcs = s->pcs;
  __block int n = 0;
  dispatch_block_t block = dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS,
                                                                QOS_CLASS_USER_INTERACTIVE, 0, ^{
    n = pumpwatch::SampleThread(main, top, pcs, mainfreeze::kMaxFrames);
  });
  block();
  s->n = n;
  bool running = false;
  ThreadCPUNs(main, &running);
  s->running = running;
  return n > 0;
}

void Emit(const mainfreeze::Record& r) {
  const pumpwatch::Images& images = PumpWatchImages();
  std::vector<std::vector<uintptr_t>> raw;
  for (const mainfreeze::Sample& s : r.samples) {
    raw.emplace_back(s.pcs, s.pcs + s.n);
  }
  bool missing = false;
  const std::map<uintptr_t, std::string> symbols = PumpWatchSymbolNames(raw, &missing);
  mainfreeze::Names names;
  const auto symbol = [&](uintptr_t pc) -> std::string {
    auto it = symbols.find(pc);
    return it == symbols.end() ? "" : it->second;
  };
  names.frame = [&](uintptr_t pc, bool) {
    const std::string sym = symbol(pc);
    return pumpwatch::FrameText(pc, images) + (sym.empty() ? "" : " " + sym);
  };
  names.function = [&](uintptr_t pc, bool) {
    std::string sym = symbol(pc);
    const size_t plus = sym.rfind(" + ");
    if (plus != std::string::npos) {
      sym = sym.substr(0, plus);
    }
    if (sym.empty()) {
      return pumpwatch::FrameText(pc, images);
    }
    const pumpwatch::Image* image = images.Find(pc);
    return (image ? std::string(image->name) + " " : std::string()) + sym;
  };
  names.image_uuid = [&](uintptr_t pc) -> std::string {
    const pumpwatch::Image* image = images.Find(pc);
    if (!image) {
      return "";
    }
    return std::string(image->name) + " " + (image->has_uuid ? pumpwatch::UUIDText(image->uuid) : "(no UUID)");
  };
  std::vector<std::string> lines = mainfreeze::RecordLines(r, g_clock, names);
  if (missing) {
    lines.push_back("no symbol names (dyld didn't answer in time): image offsets only");
  }
  const double ms = g_clock.Ms(r.length);
  const double at = CFAbsoluteTimeGetCurrent() - g_clock.Ms(NowTicks() - r.start) / 1000;
  g_recorded.store(r.number);
  g_last_record_at.store(at);
  g_last_record_ms.store(ms);
  // One line in the engine's log: a long write there would hold the log's lock against the main thread's own lines.
  // The whole record goes to the handler (the flight recorder, and a report's freezes.txt).
  std::string summary = pumpwatch::Format("main freeze #%llu: ", (unsigned long long)r.number) + lines[0];
  if (lines.size() > 1) {
    summary += "; " + lines[1];
  }
  LogLinesBounded({summary}, g_log_path);
  NSMutableArray<NSString*>* text = [NSMutableArray arrayWithCapacity:lines.size()];
  for (const std::string& l : lines) {
    [text addObject:[NSString stringWithUTF8String:l.c_str()] ?: @"?"];
  }
  uint64_t waited = 0;
  for (int k = 0; k < mainfreeze::kInputKinds; ++k) {
    waited += r.waited[k];
  }
  NSDictionary* record = @{
    @"at" : [NSDate dateWithTimeIntervalSinceReferenceDate:at],
    @"ms" : @(ms),
    @"lines" : text,
    @"inputWaited" : @(waited),
    @"inFront" : @(r.seen.in_front),
  };
  os_unfair_lock_lock(&g_handler_lock);
  void (^handler)(NSDictionary*) = g_handler;
  os_unfair_lock_unlock(&g_handler_lock);
  if (handler) {
    handler(record);
  }
}

void* WatcherMain(void*) {
  pthread_setname_np("DewEngine.MainFreeze");
  pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
  g_watcher_port.store(pthread_mach_thread_np(pthread_self()));
  Watcher watcher;
  watcher.beats = &g_beats;
  watcher.Configure(g_clock);
  watcher.loop_waiting = [] { return g_main_loop && CFRunLoopIsWaiting(g_main_loop); };
  watcher.context = [](mainfreeze::Context* c, bool end) { FillContext(c, end); };
  watcher.sample = [](mainfreeze::Sample* s) { return TakeSample(s); };
  watcher.event_name = [](int type) { return EventName(type); };
  // A copy of the record (its samples, a few hundred KB at most) for the queue: naming its frames can take a second, and
  // a freeze meanwhile would go unseen.
  watcher.emit = [](const mainfreeze::Record& r) {
    auto record = std::make_shared<mainfreeze::Record>(r);
    dispatch_async(g_emit_queue, ^{
      Emit(*record);
    });
  };
  const mainfreeze::Budget fresh = watcher.budget;
  bool urgent = false;
  for (;;) {
    if (g_reset_budget.exchange(false)) {
      watcher.budget = fresh;
    }
    uint64_t wait = g_running.load() ? watcher.Tick(NowTicks()) : Watcher::kPark;
    g_ticks.store(watcher.ticks(), std::memory_order_relaxed);
    g_parks.store(watcher.parks(), std::memory_order_relaxed);
    g_not_recorded.store(watcher.not_recorded_total(), std::memory_order_relaxed);
    g_nested_waits.store(watcher.nested_waits(), std::memory_order_relaxed);
    // On time while a freeze is due, parked on its timer, or being sampled (utility QoS gets the most timer slack and
    // the slowest wake: on a loaded Mac a 20 ms wait ran 50 ms and more); utility otherwise. A parked thread costs
    // nothing at any QoS.
    if (watcher.urgent() != urgent) {
      urgent = watcher.urgent();
      pthread_set_qos_class_self_np(urgent ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_UTILITY, 0);
    }
    if (wait == Watcher::kPark) {
      WaitForWatcher(-1);
    } else if (wait > 0) {
      WaitForWatcher((int64_t)((double)wait * g_clock.ns_per_tick));
    }
  }
  return nullptr;
}

}  // namespace

void MainFreezeInstall(CFRunLoopRef main_loop) {
  static bool tried = false;
  if (tried) {
    return;
  }
  tried = true;
  const char* off = getenv("DEW_NO_MAIN_FREEZE");
  if (off && strcmp(off, "1") == 0) {
    return;  // the A/B: no observer, timer or thread; stats say installed: false
  }
  g_kq = kqueue();
  if (g_kq < 0) {
    return;
  }
  struct kevent wake;
  EV_SET(&wake, kWakeIdent, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, nullptr);
  if (ChangeQueue(wake) != 0) {  // without its wakes the watcher couldn't start: not installed
    close(g_kq);
    g_kq = -1;
    return;
  }
  g_installed_at.store(CFAbsoluteTimeGetCurrent());
  g_main_loop = main_loop;
  g_clock = MakeClock();
  g_beats.Configure(g_clock);
  g_threshold_ns = (int64_t)(g_clock.Ms(g_beats.threshold()) * 1e6);
  g_emit_queue = dispatch_queue_create("DewEngine.MainFreeze.emit",
                                       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  // When the process started, for the record's "up".
  kinfo_proc proc = {};
  size_t size = sizeof(proc);
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  if (sysctl(mib, 4, &proc, &size, nullptr, 0) == 0) {
    g_process_start = (double)proc.kp_proc.p_starttime.tv_sec + proc.kp_proc.p_starttime.tv_usec / 1e6 -
                      kCFAbsoluteTimeIntervalSince1970;
  }
  g_in_front.store(NSApp.isActive);
  NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
  [center addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil
                  usingBlock:^(NSNotification*) { g_in_front.store(true); }];
  [center addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil
                  usingBlock:^(NSNotification*) { g_in_front.store(false); }];
  // Going to sleep, last of every observer: Core Animation's commit (before-waiting too) counts as busy.
  g_sleep_observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, kCFRunLoopBeforeWaiting, true, LONG_MAX,
                                                        ^(CFRunLoopObserverRef, CFRunLoopActivity activity) {
                                                          MainFreezeCheckpoint(activity);
                                                        });
  CFRunLoopAddObserver(main_loop, g_sleep_observer, kCFRunLoopCommonModes);
  g_installed.store(true, std::memory_order_release);  // after the clock and threshold, which stats read once it's set
}

void MainFreezeStart() {
  if (!g_installed.load() || g_running.exchange(true)) {
    return;
  }
  if (!g_thread) {
    g_log_path = LogPath();
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&g_thread, &attr, WatcherMain, nullptr);
    pthread_attr_destroy(&attr);
  }
  WakeWatcher();
}

void MainFreezeStop() {
  g_running.store(false);  // the watcher parks at its next wake (a freeze timer meanwhile wakes it to park again)
}

void MainFreezeCheckpoint(CFRunLoopActivity activity) {
  const int cp = CheckpointFor(activity);
  if (cp == mainfreeze::kNoCheckpoint || !g_installed.load(std::memory_order_relaxed)) {
    return;
  }
  switch (g_beats.Note(cp, NowTicks())) {
    case mainfreeze::kFreezeTimerArm:
      // Not while stopped (nor before the first start): no watcher to wake. A start while main is awake wakes the
      // watcher itself, and it checks on its own timed waits until main sleeps.
      if (g_running.load(std::memory_order_relaxed)) {
        ArmFreezeTimer();
      }
      break;
    case mainfreeze::kFreezeTimerCancel:
      CancelFreezeTimer();
      break;
    default:
      break;
  }
}

void MainFreezeSetHandler(void (^handler)(NSDictionary*)) {
  void (^copy)(NSDictionary*) = [handler copy];
  os_unfair_lock_lock(&g_handler_lock);
  g_handler = copy;
  os_unfair_lock_unlock(&g_handler_lock);
}

void MainFreezeResetBudgetForTesting() {
  g_reset_budget.store(true);
  WakeWatcher();
}

NSDictionary* MainFreezeStats() {
  // Off (DEW_NO_MAIN_FREEZE=1, or the kqueue refused) or not yet installed: nothing else is set up, the clock included.
  if (!g_installed.load(std::memory_order_acquire)) {
    return @{@"installed" : @NO};
  }
  NSMutableDictionary* stalls = [NSMutableDictionary dictionary];
  NSMutableArray* stall_names = [NSMutableArray array];
  for (int b = 0; b < mainfreeze::kStallBuckets; ++b) {
    stalls[@(mainfreeze::StallBucketName(b))] = @(g_beats.stalls(b));
    [stall_names addObject:@(mainfreeze::StallBucketName(b))];
  }
  NSMutableArray* delay_names = [NSMutableArray array];
  for (int b = 0; b < mainfreeze::kDelayBuckets; ++b) {
    [delay_names addObject:@(mainfreeze::DelayBucketName(b))];
  }
  NSMutableDictionary* input = [NSMutableDictionary dictionary];
  for (int k = 0; k < mainfreeze::kInputKinds; ++k) {
    NSMutableDictionary* buckets = [NSMutableDictionary dictionary];
    uint64_t total = 0;
    for (int b = 0; b < mainfreeze::kDelayBuckets; ++b) {
      buckets[@(mainfreeze::DelayBucketName(b))] = @(g_beats.delays(k, b));
      total += g_beats.delays(k, b);
    }
    input[@(mainfreeze::InputKey(k))] = @{
      @"count" : @(total),
      @"delays" : buckets,
      @"maxMs" : @(g_clock.Ms(g_beats.input_max(k))),
    };
  }
  NSMutableDictionary* d = [@{
    @"installed" : @YES,
    @"since" : [NSDate dateWithTimeIntervalSinceReferenceDate:g_installed_at.load()],
    @"freezeLengthNames" : stall_names,
    @"delayNames" : delay_names,
    @"thresholdMs" : @(g_clock.Ms(g_beats.threshold())),
    @"freezes" : @(g_beats.stalls_total()),
    @"freezeLengths" : stalls,
    @"longestMs" : @(g_clock.Ms(g_beats.longest_stall())),
    @"recorded" : @(g_recorded.load()),
    @"notRecorded" : @(g_not_recorded.load()),
    @"nestedWaits" : @(g_nested_waits.load()),
    @"checkpoints" : @(g_beats.checkpoints()),
    @"watcherTicks" : @(g_ticks.load()),
    @"watcherParks" : @(g_parks.load()),
    @"watcherCPUMs" : @((double)ThreadCPUNs(g_watcher_port.load(), nullptr) / 1e6),
    @"timerArmFailures" : @(g_arm_failures.load(std::memory_order_relaxed)),
    @"symbolLookups" : PumpWatchSymbolLookups(),
    @"input" : input,
  } mutableCopy];
  if (g_recorded.load()) {
    d[@"lastRecord"] = @{
      @"at" : [NSDate dateWithTimeIntervalSinceReferenceDate:g_last_record_at.load()],
      @"ms" : @(g_last_record_ms.load()),
    };
  }
  return d;
}

}  // namespace dew

// -[DewEngineApplication sendEvent:]'s side (DewMainFreezeInput.h).
int DewMainFreezeEventBegin(NSEvent* event) {
  int kind = -1;
  switch (event.type) {
    case NSEventTypeKeyDown:
      kind = dew::mainfreeze::kKey;
      break;
    case NSEventTypeLeftMouseDown:
    case NSEventTypeRightMouseDown:
    case NSEventTypeOtherMouseDown:
      kind = dew::mainfreeze::kClick;
      break;
    case NSEventTypeScrollWheel:
      kind = dew::mainfreeze::kScroll;
      break;
    case NSEventTypeSwipe:
    case NSEventTypeMagnify:
    case NSEventTypeRotate:
    case NSEventTypeSmartMagnify:
      kind = dew::mainfreeze::kGesture;
      break;
    default:
      break;
  }
  if (kind >= 0 && dew::g_installed.load(std::memory_order_relaxed)) {
    // NSEvent's timestamp is seconds of mach_absolute_time (system uptime, not counting sleep).
    const uint64_t at = (uint64_t)(event.timestamp * 1e9 / dew::g_clock.ns_per_tick);
    dew::g_beats.NoteInput(kind, at, dew::NowTicks());
  }
  return dew::g_beats.NoteDispatching((int)event.type);
}

void DewMainFreezeEventEnd(int previous) {
  dew::g_beats.RestoreDispatching(previous);
}
