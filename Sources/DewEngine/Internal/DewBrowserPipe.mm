// Browser-level DevTools protocol over an in-process pipe (--remote-debugging-pipe, ASCIIZ framing).
//
// Chromium's DevToolsPipeHandler reads commands from fd 3 and writes responses/events to fd 4. We create
// both pipes inside our own process before CefInitialize, so no TCP port is ever opened and no other
// process can connect (child processes don't inherit the fds: Chromium spawns with CLOEXEC_DEFAULT).
// This gives the engine a trusted browser-target session: Target.*, Extensions.* (loadUnpacked, uninstall,
// getExtensions), and attaching to extension service workers.
#import "DewInternal.h"

#include <fcntl.h>
#include <unistd.h>

#include <mutex>

namespace dew {

BrowserPipe* BrowserPipe::Get() {
  static BrowserPipe* pipe = new BrowserPipe();
  return pipe;
}

bool BrowserPipe::Prepare() {
  if (ready_) {
    return true;
  }
  if (fcntl(3, F_GETFD) != -1 || fcntl(4, F_GETFD) != -1) {
    Log("browser pipe: fds 3/4 already in use; browser-level DevTools disabled");
    return false;
  }
  int a[2], b[2];
  if (pipe(a) != 0) {
    return false;
  }
  if (pipe(b) != 0) {
    close(a[0]);
    close(a[1]);
    return false;
  }
  // Move everything above 100 first (pipe() may have returned 3/4 themselves).
  int chrome_read = fcntl(a[0], F_DUPFD, 100);
  int our_write = fcntl(a[1], F_DUPFD_CLOEXEC, 100);
  int our_read = fcntl(b[0], F_DUPFD_CLOEXEC, 100);
  int chrome_write = fcntl(b[1], F_DUPFD, 100);
  close(a[0]);
  close(a[1]);
  close(b[0]);
  close(b[1]);
  if (dup2(chrome_read, 3) != 3 || dup2(chrome_write, 4) != 4) {
    Log("browser pipe: dup2 failed");
    return false;
  }
  close(chrome_read);
  close(chrome_write);
  write_fd_ = our_write;
  read_fd_ = our_read;
  ready_ = true;

  const int fd = read_fd_;
  reader_ = [[NSThread alloc] initWithBlock:^{
    std::string buffer;
    char chunk[65536];
    while (true) {
      ssize_t n = read(fd, chunk, sizeof(chunk));
      if (n <= 0) {
        break;
      }
      buffer.append(chunk, (size_t)n);
      size_t pos;
      while ((pos = buffer.find('\0')) != std::string::npos) {
        std::string msg = buffer.substr(0, pos);
        buffer.erase(0, pos + 1);
        dispatch_async(dispatch_get_main_queue(), ^{
          BrowserPipe::Get()->OnMessage(msg);
        });
      }
    }
  }];
  reader_.name = @"DewEngine.BrowserPipe";
  [reader_ start];
  return true;
}

void BrowserPipe::Start() {}

void BrowserPipe::Send(const std::string& method,
                       const std::string& params_json,
                       const std::string& session_id,
                       DevToolsCallback callback) {
  if (!ready_) {
    if (callback) {
      callback(false, "{\"message\":\"browser pipe unavailable\"}");
    }
    return;
  }
  int id = next_id_++;
  std::string msg = "{\"id\":" + std::to_string(id) + ",\"method\":\"" + method + "\"";
  if (!params_json.empty()) {
    msg += ",\"params\":" + params_json;
  }
  if (!session_id.empty()) {
    msg += ",\"sessionId\":\"" + session_id + "\"";
  }
  msg += "}";
  msg.push_back('\0');
  if (callback) {
    pending_[id] = std::move(callback);
  }
  const char* p = msg.data();
  size_t left = msg.size();
  // The freeze heartbeat names a write that blocks (the method and size only, never the parameters).
  PumpWatchPipeWriteBegin(method, msg.size());
  while (left > 0) {
    ssize_t w = write(write_fd_, p, left);
    if (w <= 0) {
      if (errno == EINTR) {
        continue;
      }
      PumpWatchPipeWriteEnd(method, msg.size());
      Log("browser pipe: write failed (%d)", errno);
      auto it = pending_.find(id);
      if (it != pending_.end()) {
        auto cb = it->second;
        pending_.erase(it);
        cb(false, "{\"message\":\"pipe write failed\"}");
      }
      return;
    }
    p += w;
    left -= (size_t)w;
  }
  PumpWatchPipeWriteEnd(method, msg.size());
}

void BrowserPipe::OnMessage(const std::string& json) {
  NSData* data = [NSData dataWithBytes:json.data() length:json.size()];
  NSDictionary* d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![d isKindOfClass:NSDictionary.class]) {
    return;
  }
  NSNumber* mid = d[@"id"];
  if (mid) {
    auto it = pending_.find(mid.intValue);
    if (it == pending_.end()) {
      return;
    }
    DevToolsCallback cb = it->second;
    pending_.erase(it);
    id payload = d[@"error"] ?: d[@"result"] ?: @{};
    NSData* out = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    std::string s((const char*)out.bytes, out.length);
    cb(d[@"error"] == nil, s);
    return;
  }
  NSString* method = d[@"method"];
  if (!method) {
    return;
  }
  NSData* params = [NSJSONSerialization dataWithJSONObject:d[@"params"] ?: @{} options:0 error:nil];
  std::string p((const char*)params.bytes, params.length);
  std::string m = ToStd(method);
  std::string sid = ToStd(d[@"sessionId"]);
  for (auto& h : event_handlers_) {
    h(m, p, sid);
  }
}

void BrowserPipe::Shutdown() {
  // Keep the fds open: closing them makes Chromium call CloseBrowserSoon(); the process is exiting anyway.
  for (auto& it : pending_) {
    it.second(false, "{\"message\":\"shutdown\"}");
  }
  pending_.clear();
}

}  // namespace dew
