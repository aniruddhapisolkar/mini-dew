// Main-thread freeze recorder: plain C++ (no CEF, no AppKit) so Tests/DewEngineTests can run it with a fake clock.
// DewMainFreeze.mm installs it (observers, the watcher thread) and fills in what only the app can read.
//
// A freeze is the main thread going `threshold` (250 ms) without passing a run-loop checkpoint while it isn't asleep:
// one source, timer, main-queue drain, Core Animation commit or event handler that ran that long, so nothing else could.
// Checkpoints are the main run loop's entry, exit, the start of each pass (before timers) and waking; sleep starts at
// before-waiting, seen last of every observer so the commit counts as busy. The main thread only stores a few atomics
// per checkpoint, and on waking arms a one-shot kernel timer for `threshold` later that going to sleep cancels. A watcher
// thread parks on that timer whenever the main thread sleeps, so short wakes (Chromium's idle timers) never wake it: only
// the main thread staying awake `threshold` does. Then it checks at most once a threshold until the main thread sleeps
// again. On a freeze it samples the main thread's stack (every 20 ms for the first second, then every 250 ms up to 30 s),
// and once the freeze ends writes one record: its length, what was running, what waited, the Mac's state. At most
// `per_hour` records a rolling hour; freezes past that are counted, and the next record says how many.
//
// A record holds times, counts, event kinds, image file names and UUIDs, code offsets and symbol names. Never key codes,
// characters, page addresses, titles or page content.
#pragma once

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <vector>

#include "DewPumpWatch.h"

namespace dew {
namespace mainfreeze {

using pumpwatch::Format;

// Run-loop checkpoints (CFRunLoopActivity, named apart so this header needs no CoreFoundation).
enum Checkpoint : int { kNoCheckpoint = 0, kEntry, kExit, kBeforeTimers, kAfterWaiting, kBeforeWaiting };

inline const char* CheckpointName(int cp) {
  switch (cp) {
    case kEntry:
      return "entering a run loop";
    case kExit:
      return "leaving a run loop (AppKit then handles the event it got)";
    case kBeforeTimers:
      return "the start of a run-loop pass (timers, sources, then Core Animation's commit)";
    case kAfterWaiting:
      return "waking (a timer, a main-queue block or a port message)";
    case kBeforeWaiting:
      return "going to sleep";
    default:
      return "an unknown point";
  }
}

// Input measured on its way in (`-[DewEngineApplication sendEvent:]`): kinds only, never which key or where.
enum InputKind : int { kKey = 0, kClick, kScroll, kGesture, kInputKinds };

inline const char* InputName(int kind, bool plural) {
  static const char* const one[kInputKinds] = {"key press", "click", "scroll event", "gesture"};
  static const char* const many[kInputKinds] = {"key presses", "clicks", "scroll events", "gestures"};
  return kind >= 0 && kind < kInputKinds ? (plural ? many[kind] : one[kind]) : "event";
}

inline const char* InputKey(int kind) {
  static const char* const keys[kInputKinds] = {"key", "click", "scroll", "gesture"};
  return kind >= 0 && kind < kInputKinds ? keys[kind] : "other";
}

// How late input reached the main thread: under 16, 33, 50, 100, 250, 500, 1000 ms, and over.
constexpr int kDelayBuckets = 8;
constexpr double kDelayBoundsMs[kDelayBuckets - 1] = {16, 33, 50, 100, 250, 500, 1000};
// Freeze lengths: 250–500 ms, 0.5–1 s, 1–2 s, 2–5 s, 5 s and over.
constexpr int kStallBuckets = 5;
constexpr double kStallBoundsMs[kStallBuckets - 1] = {500, 1000, 2000, 5000};

inline const char* DelayBucketName(int b) {
  static const char* const names[kDelayBuckets] = {"<16ms", "<33ms", "<50ms", "<100ms", "<250ms", "<500ms", "<1s", ">=1s"};
  return names[std::min(std::max(b, 0), kDelayBuckets - 1)];
}
inline const char* StallBucketName(int b) {
  static const char* const names[kStallBuckets] = {"250-500ms", "0.5-1s", "1-2s", "2-5s", ">=5s"};
  return names[std::min(std::max(b, 0), kStallBuckets - 1)];
}

// The clock's units (mach ticks in the app, nanoseconds in tests) and the lengths the recorder works with in them.
struct Clock {
  double ns_per_tick = 1;
  uint64_t Ticks(double ms) const { return (uint64_t)(ms * 1e6 / ns_per_tick); }
  double Ms(uint64_t ticks) const { return (double)ticks * ns_per_tick / 1e6; }
};

// What Beats::Note asks of the main thread's one-shot freeze timer (DewMainFreeze.mm: a kqueue timer the parked watcher
// waits on). Armed on waking for `threshold` later; canceled on going to sleep.
enum FreezeTimer : int { kFreezeTimerKeep = 0, kFreezeTimerArm, kFreezeTimerCancel };

// What the main thread publishes. Every Note* call is the main thread's; the watcher reads.
class Beats {
 public:
  void Configure(const Clock& clock, double threshold_ms = 250) {
    clock_ = clock;
    threshold_ = clock.Ticks(threshold_ms);
    max_input_age_ = clock.Ticks(60000);
    for (int i = 0; i < kDelayBuckets - 1; ++i) {
      delay_bounds_[i] = clock.Ticks(kDelayBoundsMs[i]);
    }
    for (int i = 0; i < kStallBuckets - 1; ++i) {
      stall_bounds_[i] = clock.Ticks(kStallBoundsMs[i]);
    }
  }
  uint64_t threshold() const { return threshold_; }
  const Clock& clock() const { return clock_; }

  // A checkpoint at `now`, and what to do with the freeze timer: arm it on waking (asleep, or the first checkpoint, to
  // any other), cancel it on going to sleep. Done every time, whatever the watcher is doing: it parks without telling
  // the main thread, and a timer armed on every wake is what keeps a parked watcher from missing a freeze.
  FreezeTimer Note(int cp, uint64_t now) {
    const uint64_t prev = at_;
    // A gap the watcher saw main asleep in a nested run loop (a menu's, a modal's private mode) isn't a freeze: it is
    // left out of the counts too, as it is out of the records.
    if (prev && !asleep_ && now > prev && now - prev >= threshold_ && nested_seq.load(std::memory_order_acquire) != seq_) {
      PublishStall(prev, now);
    }
    FreezeTimer timer = kFreezeTimerKeep;
    if (cp == kBeforeWaiting) {
      if (!asleep_) {
        asleep_ = true;
        asleep_pub_.store(true, std::memory_order_seq_cst);
        timer = kFreezeTimerCancel;
      }
    } else {
      if (asleep_ || !prev) {
        asleep_ = false;
        // Stored before the caller arms the timer: a watcher that reads `asleep` after the timer wakes it sees awake.
        asleep_pub_.store(false, std::memory_order_seq_cst);
        timer = kFreezeTimerArm;
      }
    }
    at_ = now;
    cp_ = cp;
    at_pub_.store(now, std::memory_order_relaxed);
    cp_pub_.store(cp, std::memory_order_relaxed);
    seq_pub_.store(++seq_, std::memory_order_release);
    return timer;
  }

  // An input event reaching the main thread at `now`, made at `event_at` (the event's own timestamp, same clock).
  void NoteInput(int kind, uint64_t event_at, uint64_t now) {
    if (kind < 0 || kind >= kInputKinds || !event_at || event_at > now || now - event_at > max_input_age_) {
      return;  // a synthesized event without a real timestamp
    }
    const uint64_t delay = now - event_at;
    int b = 0;
    while (b < kDelayBuckets - 1 && delay >= delay_bounds_[b]) {
      ++b;
    }
    Bump(delays_[kind][b]);
    if (delay > input_max_[kind].load(std::memory_order_relaxed)) {
      input_max_[kind].store(delay, std::memory_order_relaxed);
    }
    // Made while the last freeze held the main thread: it waited for it.
    if (stall_seq_ && event_at >= stall_start_ && event_at <= stall_end_) {
      Bump(waited_[kind]);
      if (delay > waited_max_[kind].load(std::memory_order_relaxed)) {
        waited_max_[kind].store(delay, std::memory_order_relaxed);
      }
    }
  }

  // The event being handled (its NSEventType), or -1. Returns the one before, to restore (sendEvent nests).
  int NoteDispatching(int type) { return dispatching_.exchange(type, std::memory_order_relaxed); }
  void RestoreDispatching(int type) { dispatching_.store(type, std::memory_order_relaxed); }

  // The watcher's side.
  struct View {
    uint64_t seq = 0;
    uint64_t at = 0;
    int cp = 0;
    bool asleep = false;
  };
  View Read() const {
    View v;
    v.seq = seq_pub_.load(std::memory_order_acquire);
    v.at = at_pub_.load(std::memory_order_relaxed);
    v.cp = cp_pub_.load(std::memory_order_relaxed);
    v.asleep = asleep_pub_.load(std::memory_order_seq_cst);
    return v;
  }
  struct Stall {
    uint64_t seq = 0;
    uint64_t start = 0;
    uint64_t end = 0;
  };
  Stall LastStall() const {
    Stall s;
    s.seq = stall_seq_pub_.load(std::memory_order_acquire);
    s.start = stall_start_pub_.load(std::memory_order_relaxed);
    s.end = stall_end_pub_.load(std::memory_order_relaxed);
    return s;
  }
  int dispatching() const { return dispatching_.load(std::memory_order_relaxed); }
  uint64_t waited(int kind) const { return waited_[kind].load(std::memory_order_relaxed); }
  uint64_t waited_max(int kind) const { return waited_max_[kind].load(std::memory_order_relaxed); }
  uint64_t delays(int kind, int bucket) const { return delays_[kind][bucket].load(std::memory_order_relaxed); }
  uint64_t input_max(int kind) const { return input_max_[kind].load(std::memory_order_relaxed); }
  uint64_t stalls(int bucket) const { return stall_buckets_[bucket].load(std::memory_order_relaxed); }
  uint64_t stalls_total() const { return stall_seq_pub_.load(std::memory_order_relaxed); }
  uint64_t longest_stall() const { return longest_.load(std::memory_order_relaxed); }
  uint64_t checkpoints() const { return seq_pub_.load(std::memory_order_relaxed); }

  // The watcher's: the checkpoint whose following gap it saw main asleep in a nested run loop. Stored while main sleeps
  // there, so it is in place before main comes back and Note ends the gap.
  std::atomic<uint64_t> nested_seq{0};

 private:
  // Single writer: a load and a store, no read-modify-write.
  static void Bump(std::atomic<uint64_t>& a) { a.store(a.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed); }

  // Rare (a freeze just ended): counted for every one, whether or not the watcher saw it.
  void PublishStall(uint64_t start, uint64_t end) {
    const uint64_t len = end - start;
    int b = 0;
    while (b < kStallBuckets - 1 && len >= stall_bounds_[b]) {
      ++b;
    }
    Bump(stall_buckets_[b]);
    if (len > longest_.load(std::memory_order_relaxed)) {
      longest_.store(len, std::memory_order_relaxed);
    }
    for (int k = 0; k < kInputKinds; ++k) {
      waited_[k].store(0, std::memory_order_relaxed);
      waited_max_[k].store(0, std::memory_order_relaxed);
    }
    stall_start_ = start;
    stall_end_ = end;
    ++stall_seq_;
    stall_start_pub_.store(start, std::memory_order_relaxed);
    stall_end_pub_.store(end, std::memory_order_relaxed);
    stall_seq_pub_.store(stall_seq_, std::memory_order_release);
  }

  Clock clock_;
  uint64_t threshold_ = 0;
  uint64_t max_input_age_ = 0;
  uint64_t delay_bounds_[kDelayBuckets - 1] = {};
  uint64_t stall_bounds_[kStallBuckets - 1] = {};

  // The main thread's own copies.
  uint64_t seq_ = 0;
  uint64_t at_ = 0;
  int cp_ = 0;
  bool asleep_ = false;
  uint64_t stall_seq_ = 0;
  uint64_t stall_start_ = 0;
  uint64_t stall_end_ = 0;

  // Published.
  std::atomic<uint64_t> seq_pub_{0};
  std::atomic<uint64_t> at_pub_{0};
  std::atomic<int> cp_pub_{0};
  std::atomic<bool> asleep_pub_{false};
  std::atomic<uint64_t> stall_seq_pub_{0};
  std::atomic<uint64_t> stall_start_pub_{0};
  std::atomic<uint64_t> stall_end_pub_{0};
  std::atomic<uint64_t> stall_buckets_[kStallBuckets] = {};
  std::atomic<uint64_t> longest_{0};
  std::atomic<int> dispatching_{-1};
  std::atomic<uint64_t> delays_[kInputKinds][kDelayBuckets] = {};
  std::atomic<uint64_t> input_max_[kInputKinds] = {};
  std::atomic<uint64_t> waited_[kInputKinds] = {};
  std::atomic<uint64_t> waited_max_[kInputKinds] = {};
};

// At most `per_hour` records in any rolling hour.
class Budget {
 public:
  int per_hour = 6;
  uint64_t hour = 0;  // in clock units
  bool Take(uint64_t now) {
    while (!taken_.empty() && now - taken_.front() >= hour) {
      taken_.erase(taken_.begin());
    }
    if ((int)taken_.size() >= per_hour) {
      return false;
    }
    taken_.push_back(now);
    return true;
  }
  void Refund() {
    if (!taken_.empty()) {
      taken_.pop_back();
    }
  }

 private:
  std::vector<uint64_t> taken_;
};

constexpr int kMaxFrames = 128;

// One main-thread stack, innermost first (pc, link register, then the frame chain), and whether the thread was running
// (not waiting) right after it was taken.
struct Sample {
  int n = 0;
  bool running = false;
  uintptr_t pcs[kMaxFrames] = {};
};

// What the app reads around a freeze (DewMainFreeze.mm): when it's seen, and once it has ended.
struct Context {
  bool in_front = false;
  bool turn_running = false;  // a CEF pump turn
  std::string turn_wake;
  uint64_t turn_age = 0;  // clock units
  uint64_t turns_ended = 0;
  std::string loop;         // run-loop depth and modes
  uint64_t main_cpu_ns = 0;  // the main thread's CPU time so far
  uint64_t dew_cpu_ns = 0;   // the process's
  // The end's only.
  double load = 0;
  int cores = 0;
  int pressure = 1;  // 1 normal, 2 warning, 4 critical
  int thermal = 0;   // 0 nominal .. 3 critical
  bool low_power = false;
  uint64_t footprint = 0;
  double uptime_s = 0;
};

struct Record {
  uint64_t number = 0;
  uint64_t start = 0;
  uint64_t length = 0;
  bool length_exact = true;  // the main thread's own measure (false: the watcher's, if the main one was missed)
  uint64_t detected = 0;     // when the watcher saw it
  uint64_t ended_seen = 0;   // when the watcher saw it end
  int checkpoint = 0;        // the one it began after
  int dispatching = -1;      // the NSEventType being handled when it was seen
  std::string dispatching_name;
  Context seen;
  Context end;
  std::vector<Sample> samples;
  uint64_t waited[kInputKinds] = {};
  uint64_t waited_max[kInputKinds] = {};
  uint64_t not_recorded = 0;
  uint64_t not_recorded_longest = 0;
};

// Names for the record's frames: "<image> +0x<offset> <symbol> + <n>" for a frame and the function alone (no offsets)
// for grouping, plus the UUIDs of the images the stacks went through.
struct Names {
  std::function<std::string(uintptr_t pc, bool return_address)> frame;
  std::function<std::string(uintptr_t pc, bool return_address)> function;
  std::function<std::string(uintptr_t pc)> image_uuid;  // "Dew 1A2B…", or "" outside every image
};

inline const char* PressureName(int p) {
  return p >= 4 ? "critical" : p >= 2 ? "warning" : "normal";
}
inline const char* ThermalName(int t) {
  static const char* const names[] = {"nominal", "fair", "serious", "critical"};
  return names[std::min(std::max(t, 0), 3)];
}
inline std::string Bytes(uint64_t b) {
  if (b >= (1ULL << 30)) {
    return Format("%.1f GB", (double)b / (1ULL << 30));
  }
  return Format("%.0f MB", (double)b / (1ULL << 20));
}

// A stack's frames for the tree, outermost first: the link register is dropped when the frame chain's first return
// address is the same (the innermost function has its frame already).
inline std::vector<std::pair<uintptr_t, bool>> Frames(const Sample& s) {
  std::vector<std::pair<uintptr_t, bool>> out;  // pc, is a return address
  for (int i = s.n - 1; i >= 0; --i) {
    if (i == 1 && s.n > 2 && s.pcs[1] == s.pcs[2]) {
      continue;
    }
    out.emplace_back(s.pcs[i], i > 0);
  }
  return out;
}

// The samples as a call tree from the outermost frame in, each node with how many samples went through it. Branches
// with fewer than `min_share` of the samples are left out; a chain of single children stays at one indent, so only
// branching moves it right. At most `max_lines`.
inline std::vector<std::string> CallTree(const std::vector<Sample>& samples, const Names& names, double min_share = 0.1,
                                         size_t max_lines = 160) {
  struct Node {
    uintptr_t pc = 0;
    bool ret = false;
    uint32_t count = 0;
    std::map<uintptr_t, size_t> children;
  };
  std::vector<Node> nodes(1);
  for (const Sample& s : samples) {
    size_t at = 0;
    ++nodes[0].count;
    for (const auto& [pc, ret] : Frames(s)) {
      auto it = nodes[at].children.find(pc);
      size_t next;
      if (it == nodes[at].children.end()) {
        next = nodes.size();
        nodes[at].children.emplace(pc, next);
        Node n;
        n.pc = pc;
        n.ret = ret;
        nodes.push_back(n);
      } else {
        next = it->second;
      }
      ++nodes[next].count;
      at = next;
    }
  }
  const uint32_t min_count = std::max<uint32_t>(1, (uint32_t)std::ceil(min_share * samples.size()));
  std::vector<std::string> lines;
  bool cut = false;
  std::function<void(size_t, int)> walk = [&](size_t at, int indent) {
    std::vector<size_t> kept;
    for (const auto& [pc, child] : nodes[at].children) {
      if (nodes[child].count >= min_count) {
        kept.push_back(child);
      }
    }
    std::sort(kept.begin(), kept.end(), [&](size_t a, size_t b) { return nodes[a].count > nodes[b].count; });
    const int child_indent = kept.size() > 1 ? indent + 1 : indent;
    for (size_t child : kept) {
      if (lines.size() >= max_lines) {
        cut = true;
        return;
      }
      lines.push_back(Format("%*s%u %s", std::min(child_indent, 24) * 2, "", nodes[child].count,
                             names.frame(nodes[child].pc, nodes[child].ret).c_str()));
      walk(child, child_indent);
    }
  };
  walk(0, 0);
  if (cut) {
    lines.push_back(Format("… (cut at %zu lines)", max_lines));
  }
  return lines;
}

// The functions the samples were in (their innermost frame), most often first.
inline std::vector<std::pair<std::string, uint32_t>> Innermost(const std::vector<Sample>& samples, const Names& names,
                                                               size_t top = 10) {
  std::map<std::string, uint32_t> counts;
  for (const Sample& s : samples) {
    if (s.n > 0) {
      ++counts[names.function(s.pcs[0], false)];
    }
  }
  std::vector<std::pair<std::string, uint32_t>> out(counts.begin(), counts.end());
  std::stable_sort(out.begin(), out.end(), [](const auto& a, const auto& b) { return a.second > b.second; });
  if (out.size() > top) {
    out.resize(top);
  }
  return out;
}

// The record as text: what a report attaches (dew-engine.log keeps the first two lines).
inline std::vector<std::string> RecordLines(const Record& r, const Clock& clock, const Names& names) {
  std::vector<std::string> lines;
  const auto ms = [&](uint64_t ticks) { return clock.Ms(ticks); };
  const auto secs = [&](uint64_t ticks) { return clock.Ms(ticks) / 1000; };
  lines.push_back(Format("main thread held %.2f s%s (seen at %.2f s, %zu samples)", secs(r.length),
                         r.length_exact ? "" : " or more", secs(r.detected > r.start ? r.detected - r.start : 0),
                         r.samples.size()));
  std::string began = Format("began after %s; run loop %s", CheckpointName(r.checkpoint), r.seen.loop.c_str());
  if (!r.dispatching_name.empty()) {
    began += "; handling " + r.dispatching_name + " when seen";
  }
  lines.push_back(began);
  const uint64_t after = r.ended_seen > r.detected ? r.ended_seen - r.detected : 0;
  const uint64_t after_ns = (uint64_t)(clock.Ms(after) * 1e6);
  int running = 0;
  for (const Sample& s : r.samples) {
    running += s.running ? 1 : 0;
  }
  const uint64_t main_cpu = r.end.main_cpu_ns > r.seen.main_cpu_ns ? r.end.main_cpu_ns - r.seen.main_cpu_ns : 0;
  lines.push_back(Format("main thread: on CPU %.2f s of the %.2f s after it was seen; running in %d of %zu samples",
                         main_cpu / 1e9, after_ns / 1e9, running, r.samples.size()));
  std::string engine = r.seen.turn_running
                           ? Format("engine: a pump turn was running when seen (woken by %s, %.0f ms in)",
                                    r.seen.turn_wake.c_str(), ms(r.seen.turn_age))
                           : std::string("engine: no pump turn running when seen");
  const uint64_t turns = r.end.turns_ended > r.seen.turns_ended ? r.end.turns_ended - r.seen.turns_ended : 0;
  engine += Format("; %llu pump turns ended after", (unsigned long long)turns);
  lines.push_back(engine);
  std::string input = r.seen.in_front ? "input: Dew in front" : "input: Dew in the background";
  bool any = false;
  for (int k = 0; k < kInputKinds; ++k) {
    if (r.waited[k]) {
      input += Format("; %llu %s waited (longest %.0f ms)", (unsigned long long)r.waited[k],
                      InputName(k, r.waited[k] != 1), ms(r.waited_max[k]));
      any = true;
    }
  }
  if (!any) {
    input += "; no input waited";
  }
  lines.push_back(input);
  const double dew_cpu = after_ns ? 100.0 * (double)(r.end.dew_cpu_ns > r.seen.dew_cpu_ns ? r.end.dew_cpu_ns - r.seen.dew_cpu_ns : 0) /
                                        (double)after_ns
                                  : 0;
  lines.push_back(Format("Mac: load %.1f (%d cores), memory pressure %s, thermal %s, Low Power %s; Dew CPU %.0f%% "
                         "after it was seen, footprint %s, up %.1f h",
                         r.end.load, r.end.cores, PressureName(r.end.pressure), ThermalName(r.end.thermal),
                         r.end.low_power ? "on" : "off", dew_cpu, Bytes(r.end.footprint).c_str(), r.end.uptime_s / 3600));
  if (r.not_recorded) {
    lines.push_back(Format("not recorded since the last record (the hourly limit): %llu (longest %.2f s)",
                           (unsigned long long)r.not_recorded, secs(r.not_recorded_longest)));
  }
  if (r.samples.empty()) {
    lines.push_back("no samples (it ended before the first)");
    return lines;
  }
  lines.push_back(Format("innermost functions (%zu samples):", r.samples.size()));
  for (const auto& [name, count] : Innermost(r.samples, names)) {
    lines.push_back(Format("  %u %s", count, name.c_str()));
  }
  lines.push_back("call tree, outermost first (branches under 10% of the samples left out):");
  for (const std::string& l : CallTree(r.samples, names)) {
    lines.push_back("  " + l);
  }
  std::set<std::string> images;
  for (const Sample& s : r.samples) {
    for (int i = 0; i < s.n; ++i) {
      const std::string u = names.image_uuid(s.pcs[i]);
      if (!u.empty()) {
        images.insert(u);
      }
    }
  }
  std::string list;
  for (const std::string& u : images) {
    list += (list.empty() ? "" : ", ") + u;
  }
  lines.push_back("images: " + (list.empty() ? std::string("none known") : list));
  return lines;
}

// The watcher: one Tick per wake of its thread, which returns how long to wait before the next (kPark: until the main
// thread's freeze timer fires, Beats::Note). What it needs from the app is passed in, so tests drive it with a fake
// clock. Any wake may come early or for nothing (a timer that fired while it was already checking, a start): a Tick
// reads the main thread afresh each time.
class Watcher {
 public:
  static constexpr uint64_t kPark = UINT64_MAX;

  Beats* beats = nullptr;
  Budget budget;
  uint64_t period = 0;       // between checks in a handled gap or a nested run loop, and after a freeze (100 ms)
  uint64_t fast_gap = 0;     // between samples for the first `fast_for` (20 ms, 1 s)
  uint64_t fast_for = 0;
  uint64_t slow_gap = 0;     // after that (250 ms), up to `sample_for` (30 s)
  uint64_t sample_for = 0;
  uint64_t settle = 0;       // after the end, for queued input to reach the main thread (100 ms)
  size_t max_samples = 160;

  std::function<bool()> loop_waiting;      // the main run loop is asleep (in a mode whose checkpoints aren't seen)
  std::function<void(Context*, bool end)> context;
  std::function<bool(Sample*)> sample;     // one main-thread sample
  std::function<std::string(int type)> event_name;
  std::function<void(const Record&)> emit;

  void Configure(const Clock& clock) {
    period = clock.Ticks(100);
    fast_gap = clock.Ticks(20);
    fast_for = clock.Ticks(1000);
    slow_gap = clock.Ticks(250);
    sample_for = clock.Ticks(30000);
    settle = clock.Ticks(100);
    budget.hour = clock.Ticks(3600 * 1000.0);
  }

  uint64_t Tick(uint64_t now) {
    ++ticks_;
    urgent_ = false;
    switch (state_) {
      case kSampling:
        return Sampling(now);
      case kSettling:
        return Settling(now);
      case kUnrecorded:
        return Unrecorded(now);
      default:
        return Watching(now);
    }
  }

  uint64_t ticks() const { return ticks_; }
  uint64_t parks() const { return parks_; }
  uint64_t recorded() const { return recorded_; }
  uint64_t not_recorded_total() const { return not_recorded_total_; }
  uint64_t nested_waits() const { return nested_waits_; }
  bool sampling() const { return state_ == kSampling; }
  // The next wait must be on time (a freeze's check, parked on the freeze timer, or sampling): the thread waits at a
  // higher QoS, with less timer slack.
  bool urgent() const { return urgent_ || state_ == kSampling; }

 private:
  enum State { kWatching, kSampling, kSettling, kUnrecorded };

  uint64_t Watching(uint64_t now) {
    const Beats::View v = beats->Read();
    // Asleep (or no checkpoint yet): park at once. The main thread's next wake arms the freeze timer whatever the
    // watcher read, so a wake between this read and the park still wakes it if it lasts `threshold`.
    if (!v.seq || v.asleep) {
      return Park();
    }
    if (v.seq == handled_seq_) {
      return period;
    }
    // Awake: the next check exactly when the gap since the last checkpoint would turn into a freeze, on time (urgent),
    // so a late periodic check on a loaded Mac doesn't miss one of 250–350 ms. At most one wake a threshold while busy.
    const uint64_t due = v.at + beats->threshold();
    if (now < due) {
      urgent_ = true;
      return due - now;
    }
    // Asleep in a nested run loop whose mode the observers aren't in (a private one): not a freeze. The checkpoint is
    // read again after: had the gap ended and main gone to sleep in its own loop meanwhile, it's a freeze that ended.
    if (loop_waiting && loop_waiting() && beats->Read().seq == v.seq) {
      if (v.seq != nested_seq_) {
        nested_seq_ = v.seq;
        beats->nested_seq.store(v.seq, std::memory_order_release);
        ++nested_waits_;
      }
      return period;
    }
    stall_seq_ = v.seq;
    stall_start_ = v.at;
    if (!budget.Take(now)) {
      state_ = kUnrecorded;
      return period;
    }
    record_ = Record();
    record_.samples.reserve(max_samples);
    record_.start = v.at;
    record_.detected = now;
    record_.checkpoint = v.cp;
    record_.dispatching = beats->dispatching();
    if (record_.dispatching >= 0 && event_name) {
      record_.dispatching_name = event_name(record_.dispatching);
    }
    if (context) {
      context(&record_.seen, false);
    }
    state_ = kSampling;
    return Sampling(now);
  }

  uint64_t Park() {
    ++parks_;
    urgent_ = true;  // the timer that ends it is a freeze's check
    return kPark;
  }

  uint64_t Sampling(uint64_t now) {
    if (beats->Read().seq != stall_seq_) {
      return Ended(now);
    }
    if (loop_waiting && loop_waiting()) {
      if (beats->Read().seq != stall_seq_) {
        return Ended(now);  // it ended, and main went to sleep in its own loop, between the two reads
      }
      // It went to sleep in a run loop the observers don't see: what came before was busy, but its end can't be
      // timed. Not recorded; its budget is given back.
      ++nested_waits_;
      beats->nested_seq.store(stall_seq_, std::memory_order_release);
      budget.Refund();
      handled_seq_ = stall_seq_;
      record_ = Record();
      state_ = kWatching;
      return period;
    }
    const uint64_t since = now - record_.detected;
    if (record_.samples.size() < max_samples && since < sample_for && sample) {
      Sample s;
      if (sample(&s) && s.n > 0) {
        if (beats->Read().seq != stall_seq_) {
          return Ended(now);  // taken after it ended: not this freeze's
        }
        record_.samples.push_back(s);
      }
    }
    return since < fast_for ? fast_gap : slow_gap;
  }

  uint64_t Ended(uint64_t now) {
    record_.ended_seen = now;
    settle_until_ = now + settle;
    state_ = kSettling;
    return settle;
  }

  uint64_t Settling(uint64_t now) {
    if (now < settle_until_) {
      return settle_until_ - now;
    }
    const Beats::Stall s = beats->LastStall();
    if (s.start == stall_start_ && s.end > s.start) {
      record_.length = s.end - s.start;
    } else {
      record_.length = record_.ended_seen - stall_start_;
      record_.length_exact = false;
    }
    for (int k = 0; k < kInputKinds; ++k) {
      record_.waited[k] = s.start == stall_start_ ? beats->waited(k) : 0;
      record_.waited_max[k] = s.start == stall_start_ ? beats->waited_max(k) : 0;
    }
    if (context) {
      context(&record_.end, true);
    }
    record_.not_recorded = not_recorded_;
    record_.not_recorded_longest = not_recorded_longest_;
    record_.number = ++recorded_;
    not_recorded_ = 0;
    not_recorded_longest_ = 0;
    handled_seq_ = stall_seq_;
    if (emit) {
      emit(record_);
    }
    record_ = Record();
    state_ = kWatching;
    return period;
  }

  uint64_t Unrecorded(uint64_t now) {
    if (beats->Read().seq == stall_seq_) {
      const bool waiting = loop_waiting && loop_waiting();
      if (beats->Read().seq == stall_seq_) {
        if (waiting) {
          ++nested_waits_;
          beats->nested_seq.store(stall_seq_, std::memory_order_release);
          handled_seq_ = stall_seq_;
          state_ = kWatching;
        }
        return period;
      }
    }
    const Beats::Stall s = beats->LastStall();
    const uint64_t len = s.start == stall_start_ && s.end > s.start ? s.end - s.start : now - stall_start_;
    ++not_recorded_;
    ++not_recorded_total_;
    not_recorded_longest_ = std::max(not_recorded_longest_, len);
    handled_seq_ = stall_seq_;
    state_ = kWatching;
    return period;
  }

  State state_ = kWatching;
  bool urgent_ = false;
  Record record_;
  uint64_t stall_seq_ = 0;
  uint64_t stall_start_ = 0;
  uint64_t handled_seq_ = 0;
  uint64_t nested_seq_ = 0;
  uint64_t settle_until_ = 0;
  uint64_t not_recorded_ = 0;
  uint64_t not_recorded_longest_ = 0;
  uint64_t not_recorded_total_ = 0;
  uint64_t ticks_ = 0;
  uint64_t parks_ = 0;
  uint64_t recorded_ = 0;
  uint64_t nested_waits_ = 0;
};

}  // namespace mainfreeze
}  // namespace dew
