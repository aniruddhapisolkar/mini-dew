// Freeze heartbeat for the message pump: plain C++ (no CEF, no AppKit) so Tests/DewEngineTests can run it with a fake
// clock. DewMessagePump.mm writes the records; DewPumpWatch.mm runs the watchdog that reads them off the main thread.
//
// Pages have been seen to stop answering while the app stayed alive, once with one CefDoMessageLoopWork running for
// 130 s. The heartbeat names what the main thread was doing when it happens again: every turn publishes its id and start
// time; a background timer (1 Hz) checks it and, once a turn has run past 2 s, writes one bounded report to
// dew-engine.log (main-thread stack samples, run-loop depth and modes, the browser pipe's write in flight, the latest
// run-loop and pipe events). It only reads atomics and never waits for the main thread, so a stuck main thread can't
// stall it, and nothing it does changes what the pump schedules.
#pragma once

#include <cxxabi.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>

#include <atomic>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

namespace dew {
namespace pumpwatch {

constexpr uint64_t kNsPerMs = 1000000;
constexpr uint64_t kNsPerSecond = 1000000000;

// The turn running now. Written by the main thread at the start and end of each turn, read by the watchdog.
struct Turn {
  uint64_t id = 0;        // 0: no turn running
  uint64_t start_ns = 0;  // the pump's clock (mach absolute time, in ns)
  const char* wake = "";  // what started it (a static name: DewMessagePump.mm's kWakeNames)
  uint64_t loop_wakes_at_start = 0;
  uint64_t deferred_at_start = 0;
};

class ActiveTurn {
 public:
  // Fields first, the id last: a reader that sees the same id before and after reading the fields has that turn's.
  void Begin(const Turn& t) {
    start_ns_.store(t.start_ns);
    wake_.store(t.wake);
    loop_wakes_.store(t.loop_wakes_at_start);
    deferred_.store(t.deferred_at_start);
    id_.store(t.id);
  }
  void End() { id_.store(0); }
  // A consistent copy, or {id 0} while no turn runs (or when the main thread keeps changing it, which means it isn't
  // stuck).
  Turn Read() const {
    for (int attempt = 0; attempt < 4; ++attempt) {
      Turn t;
      t.id = id_.load();
      if (!t.id) {
        return Turn{};
      }
      t.start_ns = start_ns_.load();
      t.wake = wake_.load();
      t.loop_wakes_at_start = loop_wakes_.load();
      t.deferred_at_start = deferred_.load();
      if (id_.load() == t.id) {
        return t;
      }
    }
    return Turn{};
  }

 private:
  std::atomic<uint64_t> id_{0};
  std::atomic<uint64_t> start_ns_{0};
  std::atomic<const char*> wake_{""};
  std::atomic<uint64_t> loop_wakes_{0};
  std::atomic<uint64_t> deferred_{0};
};

// Decides when to write a report about a turn (once per turn):
// - at the first check after it has run `threshold_ns`, when the budget allows: at most `max_reports` a run, `min_gap_ns`
//   apart. A turn the gap holds back is reported at a later check, once the gap has passed;
// - when the budget is spent (menus held open for seconds run inside a turn too), a turn that has run `escalate_ns` is
//   reported anyway, at most `max_escalations` times a run.
class Detector {
 public:
  uint64_t threshold_ns = 2 * kNsPerSecond;
  uint64_t min_gap_ns = 60 * kNsPerSecond;
  uint32_t max_reports = 10;
  uint64_t escalate_ns = 30 * kNsPerSecond;
  uint32_t max_escalations = 3;

  bool Check(const Turn& t, uint64_t now_ns) {
    if (!t.id || now_ns < t.start_ns || now_ns - t.start_ns < threshold_ns) {
      return false;
    }
    if (t.id != counted_turn_) {
      counted_turn_ = t.id;
      ++long_turns_;
    }
    if (t.id == reported_turn_) {
      return false;
    }
    const bool budget = normal_reports_ < max_reports && (!reports_ || now_ns - last_report_ns_ >= min_gap_ns);
    const bool escalate = !budget && now_ns - t.start_ns >= escalate_ns && escalations_ < max_escalations;
    if (!budget && !escalate) {
      return false;
    }
    ++(budget ? normal_reports_ : escalations_);
    ++reports_;
    reported_turn_ = t.id;
    last_report_ns_ = now_ns;
    return true;
  }
  uint64_t long_turns() const { return long_turns_; }  // turns seen running past the threshold
  uint32_t reports() const { return reports_; }        // every report; the latest one's number

 private:
  uint64_t counted_turn_ = 0;
  uint64_t reported_turn_ = 0;
  uint64_t long_turns_ = 0;
  uint32_t reports_ = 0;
  uint32_t normal_reports_ = 0;
  uint32_t escalations_ = 0;
  uint64_t last_report_ns_ = 0;
};

// The id of a "turn" that is really a browser-pipe write blocking the main thread outside any pump turn (Swift and
// Objective-C callers send from the main thread): pages stop just the same, since no turn can start.
constexpr uint64_t kOutsideTurn = 1ULL << 63;

// A short name copied into atomics (the watchdog reads it while the main thread may be writing it).
constexpr size_t kNameWords = 6;  // 47 characters and a NUL
struct Name {
  std::atomic<uint64_t> words[kNameWords] = {};
  void Set(const char* s, size_t n) {
    char buf[kNameWords * 8] = {};
    std::memcpy(buf, s, n < sizeof(buf) - 1 ? n : sizeof(buf) - 1);
    for (size_t i = 0; i < kNameWords; ++i) {
      uint64_t w;
      std::memcpy(&w, buf + i * 8, 8);
      words[i].store(w, std::memory_order_relaxed);
    }
  }
  std::string Get() const {
    char buf[kNameWords * 8];
    for (size_t i = 0; i < kNameWords; ++i) {
      const uint64_t w = words[i].load(std::memory_order_relaxed);
      std::memcpy(buf + i * 8, &w, 8);
    }
    buf[sizeof(buf) - 1] = 0;
    return std::string(buf);
  }
};

enum EventKind : int { kEventNone = 0, kEventLoopEntry, kEventLoopExit, kEventPipeWrite };

struct Event {
  int kind = kEventNone;
  uint64_t at_ns = 0;
  int depth = 0;           // loop events: the depth after it
  int mode = 0;            // loop events: Modes index
  uint64_t bytes = 0;      // pipe writes
  uint64_t took_ns = 0;    // pipe writes
  std::string method;      // pipe writes: the DevTools method (no parameters)
};

// The latest events, oldest first. Any thread writes; each slot has a sequence number so a reader skips one that is
// being written.
template <size_t N>
class Ring {
 public:
  void Add(int kind, uint64_t at_ns, int depth, int mode, uint64_t bytes, uint64_t took_ns, const char* method,
           size_t method_len) {
    const uint64_t n = next_.fetch_add(1, std::memory_order_relaxed);
    Slot& s = slots_[n % N];
    s.seq.store(2 * n + 1, std::memory_order_relaxed);  // odd: being written
    std::atomic_thread_fence(std::memory_order_release);  // ...before any of the fields below
    s.kind.store(kind, std::memory_order_relaxed);
    s.at_ns.store(at_ns, std::memory_order_relaxed);
    s.depth.store(depth, std::memory_order_relaxed);
    s.mode.store(mode, std::memory_order_relaxed);
    s.bytes.store(bytes, std::memory_order_relaxed);
    s.took_ns.store(took_ns, std::memory_order_relaxed);
    s.method.Set(method ? method : "", method ? method_len : 0);
    s.seq.store(2 * n + 2, std::memory_order_release);
  }
  std::vector<Event> Snapshot() const {
    std::vector<Event> out;
    const uint64_t end = next_.load(std::memory_order_acquire);
    for (uint64_t n = end > N ? end - N : 0; n < end; ++n) {
      const Slot& s = slots_[n % N];
      if (s.seq.load(std::memory_order_acquire) != 2 * n + 2) {
        continue;  // being written, or already reused
      }
      Event e;
      e.kind = s.kind.load(std::memory_order_relaxed);
      e.at_ns = s.at_ns.load(std::memory_order_relaxed);
      e.depth = s.depth.load(std::memory_order_relaxed);
      e.mode = s.mode.load(std::memory_order_relaxed);
      e.bytes = s.bytes.load(std::memory_order_relaxed);
      e.took_ns = s.took_ns.load(std::memory_order_relaxed);
      e.method = s.method.Get();
      std::atomic_thread_fence(std::memory_order_acquire);
      if (s.seq.load(std::memory_order_relaxed) == 2 * n + 2) {
        out.push_back(std::move(e));
      }
    }
    return out;
  }

 private:
  struct Slot {
    std::atomic<uint64_t> seq{0};
    std::atomic<int> kind{0};
    std::atomic<uint64_t> at_ns{0};
    std::atomic<int> depth{0};
    std::atomic<int> mode{0};
    std::atomic<uint64_t> bytes{0};
    std::atomic<uint64_t> took_ns{0};
    Name method;
  };
  Slot slots_[N];
  std::atomic<uint64_t> next_{0};
};

// Run-loop modes as the report names them (index 0: one the heartbeat doesn't know, e.g. a private mode).
constexpr int kModeCount = 5;
inline const char* ModeName(int mode) {
  static const char* const names[kModeCount] = {"other", "default", "event tracking (a menu or a drag)", "modal panel",
                                               "common"};
  return mode >= 0 && mode < kModeCount ? names[mode] : names[0];
}

constexpr int kMaxDepth = 8;

// Everything a report says, read off the main thread.
struct Snapshot {
  Turn turn;
  uint64_t now_ns = 0;
  bool in_work = false;
  bool nested_pump_waiting = false;  // a pump call came during the turn and was deferred (DewMessagePump's g_reentered)
  uint64_t deferred_since_start = 0;
  uint64_t loop_wakes_since_start = 0;
  int depth = 0;
  std::vector<int> modes;  // outermost first
  bool pipe_writing = false;
  std::string pipe_method;
  uint64_t pipe_bytes = 0;
  uint64_t pipe_write_running_ns = 0;
  bool has_last_write = false;
  std::string last_write_method;
  uint64_t last_write_bytes = 0;
  uint64_t last_write_took_ns = 0;
  uint64_t last_write_ago_ns = 0;
  std::vector<Event> recent;
  std::vector<std::vector<std::string>> samples;  // main-thread stacks, one frame per string, innermost first
  bool turn_ended = false;                         // before the samples were all taken (later ones were dropped)
  bool symbols_missing = false;                    // dladdr didn't answer in time (dyld busy): image offsets only
};

inline std::string Format(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
inline std::string Format(const char* fmt, ...) {
  char buf[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  return std::string(buf);
}

inline double Seconds(uint64_t ns) {
  return (double)ns / kNsPerSecond;
}
inline double Millis(uint64_t ns) {
  return (double)ns / kNsPerMs;
}

// A thread's stack: program counter, link register, then the frame chain within [sp, stack_top), read while the
// thread is suspended. Nothing between suspend and resume allocates, locks or logs, so a thread suspended while holding
// the allocator's or the log's lock can't block the reader. Never samples the calling thread. arm64 only (0 elsewhere).
inline int SampleThread(thread_act_t thread, uintptr_t stack_top, uintptr_t* pcs, int max) {
#if defined(__arm64__)
  if (thread == MACH_PORT_NULL || !stack_top || max < 2 || thread == pthread_mach_thread_np(pthread_self())) {
    return 0;
  }
  if (thread_suspend(thread) != KERN_SUCCESS) {
    return 0;
  }
  int n = 0;
  arm_thread_state64_t st;
  mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
  if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&st, &count) == KERN_SUCCESS) {
    const uintptr_t sp = (uintptr_t)arm_thread_state64_get_sp(st);
    uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(st);
    pcs[n++] = (uintptr_t)arm_thread_state64_get_pc(st);
    pcs[n++] = (uintptr_t)arm_thread_state64_get_lr(st);  // the caller, when the innermost function has no frame yet
    while (n < max && fp >= sp && fp + 2 * sizeof(uintptr_t) <= stack_top && (fp & 0xf) == 0) {
      const uintptr_t* frame = (const uintptr_t*)fp;
      const uintptr_t next = frame[0];
      const uintptr_t ret = frame[1];
      if (!ret) {
        break;
      }
      pcs[n++] = ret;
      if (next <= fp) {
        break;
      }
      fp = next;
    }
  }
  thread_resume(thread);
  for (int i = 0; i < n; ++i) {
    pcs[i] &= 0x00007fffffffffffULL;  // no pointer-authentication bits
  }
  return n;
#else
  (void)thread;
  (void)stack_top;
  (void)pcs;
  (void)max;
  return 0;
#endif
}

// The images loaded when the heartbeat was installed (the app, its frameworks, CEF), with their __TEXT ranges, so a
// frame is named "<image> +0x<offset>" without asking dyld: dladdr can wait for dyld's lock, which a stuck main thread
// may hold. Filled once before the watchdog starts; read-only after.
struct Image {
  uintptr_t start = 0;
  uintptr_t end = 0;
  char name[64] = {};  // the image's file name only, never its folder
  uint8_t uuid[16] = {};  // LC_UUID: matches the build's dSYM, to name its frames later (all zero: none)
  bool has_uuid = false;
};

// "1A2B3C4D-…" (uppercase, as dwarfdump prints it).
inline std::string UUIDText(const uint8_t* u) {
  return Format("%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X", u[0], u[1], u[2], u[3], u[4],
                u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]);
}

class Images {
 public:
  static constexpr size_t kMax = 2048;
  void Add(uintptr_t start, uintptr_t end, const char* path, const uint8_t* uuid = nullptr) {
    if (count_ >= kMax || !path) {
      return;
    }
    const char* slash = strrchr(path, '/');
    Image& image = images_[count_++];
    image.start = start;
    image.end = end;
    snprintf(image.name, sizeof(image.name), "%s", slash ? slash + 1 : path);
    if (uuid) {
      memcpy(image.uuid, uuid, sizeof(image.uuid));
      image.has_uuid = true;
    }
  }
  const Image* Find(uintptr_t pc) const {
    for (size_t i = 0; i < count_; ++i) {
      if (pc >= images_[i].start && pc < images_[i].end) {
        return &images_[i];
      }
    }
    return nullptr;
  }
  size_t count() const { return count_; }
  // Every image loaded now (call it before the watchdog starts).
  void LoadFromDyld() {
    const uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; ++i) {
      const auto* header = (const struct mach_header_64*)_dyld_get_image_header(i);
      const char* path = _dyld_get_image_name(i);
      if (!header || header->magic != MH_MAGIC_64) {
        continue;
      }
      const auto* cmd = (const struct load_command*)(header + 1);
      uintptr_t text_size = 0;
      const uint8_t* uuid = nullptr;
      for (uint32_t c = 0; c < header->ncmds; ++c) {
        if (cmd->cmd == LC_SEGMENT_64) {
          const auto* seg = (const struct segment_command_64*)cmd;
          if (strcmp(seg->segname, "__TEXT") == 0) {
            text_size = seg->vmsize;
          }
        } else if (cmd->cmd == LC_UUID) {
          uuid = ((const struct uuid_command*)cmd)->uuid;
        }
        cmd = (const struct load_command*)((const char*)cmd + cmd->cmdsize);
      }
      if (text_size) {
        Add((uintptr_t)header, (uintptr_t)header + text_size, path, uuid);
      }
    }
  }

 private:
  Image images_[kMax];
  size_t count_ = 0;
};

// "<image> +0x<offset>", or the bare address in an image loaded later.
inline std::string FrameText(uintptr_t pc, const Images& images) {
  if (const Image* image = images.Find(pc)) {
    return Format("%s +0x%llx", image->name, (unsigned long long)(pc - image->start));
  }
  return Format("0x%llx", (unsigned long long)pc);
}

// "<symbol> + <offset>" from dladdr (demangled), or "" when it has none. dladdr may wait for dyld's lock: call it only
// where waiting can't hold up the report (DewPumpWatch.mm gives it a bounded time on a thread of its own).
inline std::string SymbolName(uintptr_t pc, bool return_address) {
  Dl_info info = {};
  // A return address points after the call: look up the call itself.
  const uintptr_t lookup = return_address && pc ? pc - 1 : pc;
  if (!dladdr((const void*)lookup, &info) || !info.dli_sname) {
    return "";
  }
  int status = 0;
  char* demangled = abi::__cxa_demangle(info.dli_sname, nullptr, nullptr, &status);
  std::string name = status == 0 && demangled ? demangled : info.dli_sname;
  free(demangled);
  if (name.size() > 160) {
    name = name.substr(0, 157) + "...";
  }
  return Format("%s + %llu", name.c_str(), (unsigned long long)(pc - (uintptr_t)info.dli_saddr));
}

// The report's lines, each prefixed "pump freeze #<n>:". Names only what the engine log already may: DevTools method
// names, byte counts, run-loop modes, code locations (image name and offset, symbol; a bare code address for an image loaded after install). Never
// parameters or page addresses.
inline std::vector<std::string> ReportLines(uint32_t number, const Snapshot& s) {
  std::vector<std::string> lines;
  const std::string p = Format("pump freeze #%u:", number);
  const uint64_t running = s.now_ns > s.turn.start_ns ? s.now_ns - s.turn.start_ns : 0;
  if (s.turn.id & kOutsideTurn) {
    lines.push_back(Format("%s no pump turn is running: a browser-pipe write on the main thread has been blocking for "
                           "%.1f s; %llu pump calls deferred since, the main run loop woke %llu times since",
                           p.c_str(), Seconds(running), (unsigned long long)s.deferred_since_start,
                           (unsigned long long)s.loop_wakes_since_start));
  } else {
    lines.push_back(Format("%s turn %llu (woken by %s) has been running %.1f s; in work %s, %llu pump calls deferred "
                           "since it started%s, the main run loop woke %llu times since",
                           p.c_str(), (unsigned long long)s.turn.id, s.turn.wake, Seconds(running),
                           s.in_work ? "yes" : "no", (unsigned long long)s.deferred_since_start,
                           s.nested_pump_waiting ? " (one waiting)" : "", (unsigned long long)s.loop_wakes_since_start));
  }
  std::string modes;
  for (size_t i = 0; i < s.modes.size(); ++i) {
    modes += (i ? " > " : "") + std::string(ModeName(s.modes[i]));
  }
  // Only loops in the common modes are seen: a nested loop in a private mode shows in the stack, not here.
  lines.push_back(Format("%s run loop depth (common modes) %d%s%s", p.c_str(), s.depth, modes.empty() ? "" : ": ",
                         modes.c_str()));
  std::string pipe = s.pipe_writing ? Format("%s browser pipe: writing %s (%llu bytes) for %.1f ms", p.c_str(),
                                             s.pipe_method.c_str(), (unsigned long long)s.pipe_bytes,
                                             Millis(s.pipe_write_running_ns))
                                    : p + " browser pipe: no write in progress";
  if (s.has_last_write) {
    pipe += Format("; last write %s (%llu bytes) took %.2f ms, %.1f s ago", s.last_write_method.c_str(),
                   (unsigned long long)s.last_write_bytes, Millis(s.last_write_took_ns), Seconds(s.last_write_ago_ns));
  }
  lines.push_back(pipe);
  for (const Event& e : s.recent) {
    const double at = e.at_ns >= s.turn.start_ns ? Seconds(e.at_ns - s.turn.start_ns)
                                                 : -Seconds(s.turn.start_ns - e.at_ns);
    if (e.kind == kEventLoopEntry || e.kind == kEventLoopExit) {
      lines.push_back(Format("%s   %+.3f s %s %s, depth %d", p.c_str(), at,
                             e.kind == kEventLoopEntry ? "entered" : "left", ModeName(e.mode), e.depth));
    } else if (e.kind == kEventPipeWrite) {
      lines.push_back(Format("%s   %+.3f s pipe write %s (%llu bytes) took %.2f ms", p.c_str(), at, e.method.c_str(),
                             (unsigned long long)e.bytes, Millis(e.took_ns)));
    }
  }
  if (s.turn_ended) {
    lines.push_back(Format("%s the turn ended after %zu of the main thread's samples", p.c_str(), s.samples.size()));
  }
  if (s.symbols_missing) {
    lines.push_back(p + " no symbol names (dyld didn't answer in time): image offsets only");
  }
  for (size_t i = 0; i < s.samples.size(); ++i) {
    if (i > 0 && s.samples[i] == s.samples[i - 1]) {
      lines.push_back(Format("%s main thread, sample %zu: same as the one before", p.c_str(), i + 1));
      continue;
    }
    lines.push_back(Format("%s main thread, sample %zu:", p.c_str(), i + 1));
    for (size_t f = 0; f < s.samples[i].size(); ++f) {
      lines.push_back(Format("%s   %2zu %s", p.c_str(), f, s.samples[i][f].c_str()));
    }
  }
  return lines;
}

// One watchdog check: decides, takes the snapshot and writes the report. The clock, snapshot and sink are passed in,
// so tests drive it with a fake clock.
class Watch {
 public:
  Detector detector;
  std::function<uint64_t()> now;
  std::function<Turn()> read_turn;
  std::function<Snapshot(const Turn&, uint64_t now_ns)> snapshot;
  std::function<void(const std::vector<std::string>& lines, uint32_t number, const Turn&)> write;

  void Tick() {
    ++ticks_;
    const Turn t = read_turn();
    if (!t.id) {
      return;
    }
    const uint64_t n = now();
    if (!detector.Check(t, n)) {
      return;
    }
    write(ReportLines(detector.reports(), snapshot(t, n)), detector.reports(), t);
  }
  uint64_t ticks() const { return ticks_; }

 private:
  uint64_t ticks_ = 0;
};

}  // namespace pumpwatch
}  // namespace dew
