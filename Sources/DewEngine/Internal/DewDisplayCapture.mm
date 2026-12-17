// Screen sharing picked in the app (Chromium patch 0053, docs/engine-cef-patches/pending): a getDisplayMedia request is
// answered with the source the person picked in Dew's picker, one of Dew's pages (tab capture) or a window or a screen
// picked next in macOS's own picker (SCContentSharingPicker, Chromium's UseSCContentSharingPicker). Each share then
// reports to the page that runs it (DewBrowser's screenShare*): started, switched to another page, ended. Without the
// patch the app keeps its Allow / Don't allow card and CEF shares the whole first screen.
#import "DewInternal.h"

#include <dlfcn.h>
#include <stdlib.h>

using namespace dew;

namespace {

struct DisplayCaptureExports {
  int (*setHandler)(void (*)(void*, uint64_t, int, int, int, int, int), void*) = nullptr;
  uint64_t (*current)() = nullptr;
  int (*hints)(uint64_t, char*, size_t) = nullptr;
  int64_t (*choose)(uint64_t, int, int, int) = nullptr;
  int (*stop)(uint64_t) = nullptr;
  int (*switchTo)(uint64_t, int) = nullptr;
};

const DisplayCaptureExports& Exports() {
  static const DisplayCaptureExports exports = [] {
    DisplayCaptureExports e;
    if (!FrameworkImage()) {
      return e;
    }
    // Patch 0053's exports, dew_….
    e.setHandler = (decltype(e.setHandler))EngineExport("display_capture_set_handler_v1");
    e.current = (decltype(e.current))EngineExport("display_capture_current_v1");
    e.hints = (decltype(e.hints))EngineExport("display_capture_hints_v1");
    e.choose = (decltype(e.choose))EngineExport("display_capture_choose_v1");
    e.stop = (decltype(e.stop))EngineExport("display_capture_stop_v1");
    e.switchTo = (decltype(e.switchTo))EngineExport("display_capture_switch_v1");
    if (!e.setHandler || !e.current || !e.hints || !e.choose || !e.stop || !e.switchTo) {
      e = DisplayCaptureExports();
    }
    return e;
  }();
  return exports;
}

// A share started, switched (state 1) or ended (0): told to the page that runs it.
void OnShare(void*, uint64_t share, int capturer, int kind, int shared, int canSwitch, int state) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:capturer];
  Log("screen share %llu: browser %d kind=%d shared=%d switch=%d %s", (unsigned long long)share, capturer, kind, shared,
      canSwitch, state ? "on" : "ended");
  [browser onScreenShare:share kind:kind sharedBrowser:shared canSwitch:canSwitch != 0 running:state != 0];
}

}  // namespace

namespace dew {

bool DisplayCaptureSupported() {
  return Exports().setHandler != nullptr && !getenv("DEW_ENGINE_NO_SCREEN_SHARE_PICKER");
}

void InstallDisplayCaptureHandler() {
  if (!DisplayCaptureSupported()) {
    Log("screen share picker: %s; shares go through CEF (the whole first screen)",
        Exports().setHandler ? "off (DEW_ENGINE_NO_SCREEN_SHARE_PICKER)" : "no patch 0053 exports");
    return;
  }
  Exports().setHandler(&OnShare, nullptr);
  Log("screen share picker: the app picks a page, or macOS's picker a window or a screen (patch 0053)");
}

uint64_t DisplayCaptureCurrentRequest() {
  return DisplayCaptureSupported() ? Exports().current() : 0;
}

NSDictionary<NSString*, id>* DisplayCaptureHints(uint64_t request) {
  if (!request || !DisplayCaptureSupported()) {
    return nil;
  }
  char buffer[1024];
  if (Exports().hints(request, buffer, sizeof(buffer)) < 0) {
    return nil;
  }
  NSData* data = [NSData dataWithBytes:buffer length:strlen(buffer)];
  id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

int64_t DisplayCaptureChoose(uint64_t request, int kind, int pageBrowser, bool sound) {
  return DisplayCaptureSupported() ? Exports().choose(request, kind, pageBrowser, sound ? 1 : 0) : -1;
}

bool DisplayCaptureStop(uint64_t share) {
  return DisplayCaptureSupported() && Exports().stop(share) == 1;
}

bool DisplayCaptureSwitch(uint64_t share, int pageBrowser) {
  return DisplayCaptureSupported() && Exports().switchTo(share, pageBrowser) == 1;
}

}  // namespace dew
