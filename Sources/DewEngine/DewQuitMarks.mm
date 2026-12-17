#import <Foundation/Foundation.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

#include "Internal/DewQuitMarks.h"

namespace dew {

namespace {

bool QuitMarksOn() {
  static const bool on = [] {
    const char* value = getenv("DEW_QUIT_MARKS");
    return value != nullptr && strcmp(value, "1") == 0;
  }();
  return on;
}

double NowUnixMs() {
  struct timeval now;
  gettimeofday(&now, nullptr);
  return (double)now.tv_sec * 1000.0 + (double)now.tv_usec / 1000.0;
}

// The process's start (the kernel's), in Unix ms: the app's QuitMarks counts from the same point.
double ProcessStartUnixMs() {
  static const double start = [] {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &size, nullptr, 0) != 0) {
      return NowUnixMs();
    }
    const struct timeval started = info.kp_proc.p_un.__p_starttime;
    return (double)started.tv_sec * 1000.0 + (double)started.tv_usec / 1000.0;
  }();
  return start;
}

}  // namespace

void QuitMark(const char* name) {
  if (!QuitMarksOn()) {
    return;
  }
  char line[192];
  const int n = snprintf(line, sizeof(line), "dew quit: %s %.1f ms\n", name, NowUnixMs() - ProcessStartUnixMs());
  if (n > 0) {
    (void)write(STDERR_FILENO, line, (size_t)(n < (int)sizeof(line) ? n : (int)sizeof(line) - 1));
  }
}

}  // namespace dew
