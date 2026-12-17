// Extensions' chrome.debugger sessions, told to the app (Chromium patch 0075).
//
// Chrome shows its own "started debugging this browser" bar while an extension has a chrome.debugger session, unless
// `silent-debugger-extension-api` is set, which Dew sets (Chrome's bar is Chrome's UI). With the patch, every session is
// told to the delegate as it attaches (`engine:extensionDebuggerAttached:`, which may refuse it) and as it goes
// (`engine:extensionDebuggerDetached:`), whatever the switch, so the app shows which extension is on which page and can
// end a session (`detachExtensionDebugger:`) as Chrome's bar's Cancel does. Without the patch's exports nothing is
// registered and nothing changes.
#import "DewInternal.h"

using namespace dew;

@implementation DewExtensionDebuggerSession

- (instancetype)initWithID:(NSInteger)sessionID
               extensionID:(NSString*)extensionID
                      name:(NSString*)name
                   browser:(NSInteger)browserIdentifier
                targetKind:(NSString*)targetKind {
  if ((self = [super init])) {
    _sessionID = sessionID;
    _extensionID = [extensionID copy];
    _name = [name copy];
    _browserIdentifier = browserIdentifier;
    _targetKind = [targetKind copy];
  }
  return self;
}

@end

namespace {

using AttachedFn = bool (*)(int id, const char* extension_id, const char* name, int browser_id, const char* kind,
                            const char* url);
using DetachedFn = void (*)(int id);

struct DebuggerExports {
  void (*setHandler)(AttachedFn, DetachedFn) = nullptr;
  bool (*detach)(int id) = nullptr;
};

const DebuggerExports& Exports() {
  static const DebuggerExports exports = [] {
    DebuggerExports e;
    void* handle = FrameworkImage();
    if (!handle || !dew::EngineExport(handle, "extension_debugger_v1")) {
      return e;
    }
    e.setHandler = (void (*)(AttachedFn, DetachedFn))dew::EngineExport(handle, "extension_debugger_set_handler");
    e.detach = (bool (*)(int))dew::EngineExport(handle, "extension_debugger_detach");
    if (!e.setHandler || !e.detach) {
      e = DebuggerExports();
    }
    return e;
  }();
  return exports;
}

__weak DewEngineCore* g_debuggerEngine;
BOOL g_reported = NO;
// Inside the delegate's answer to an attach: a detach asked meanwhile is refused (Chrome's attach is still running, and a
// detach would free the session under it). The app refuses an attach instead.
BOOL g_answering = NO;

NSString* String(const char* s) {
  return s ? ([NSString stringWithUTF8String:s] ?: @"") : @"";
}

// On Chrome's UI thread (the main thread), inside its attach: the delegate answers at once. The URL isn't passed on
// (nothing here needs it, and it's the person's).
bool Attached(int sessionID, const char* extensionID, const char* name, int browserID, const char* kind, const char*) {
  DewEngineCore* engine = g_debuggerEngine;
  if (!engine || engine.isQuitting || engine.isShutDown) {
    return true;
  }
  id<DewEngineDelegate> delegate = engine.delegate;
  if (![delegate respondsToSelector:@selector(engine:extensionDebuggerAttached:)]) {
    return true;
  }
  DewExtensionDebuggerSession* session = [[DewExtensionDebuggerSession alloc] initWithID:sessionID
                                                                           extensionID:String(extensionID)
                                                                                  name:String(name)
                                                                               browser:browserID
                                                                            targetKind:String(kind)];
  g_answering = YES;
  const BOOL allowed = [delegate engine:engine extensionDebuggerAttached:session];
  g_answering = NO;
  Log("extension debugger %d: %s on browser %d (%s)%s", sessionID, session.extensionID.UTF8String, browserID,
      session.targetKind.UTF8String, allowed ? "" : ": refused (stopped)");
  return allowed;
}

// From the session's destructor: told on a later turn, out of Chrome's teardown.
void Detached(int sessionID) {
  Log("extension debugger %d: detached", sessionID);
  dispatch_async(dispatch_get_main_queue(), ^{
    DewEngineCore* engine = g_debuggerEngine;
    id<DewEngineDelegate> delegate = engine.delegate;
    if (engine && [delegate respondsToSelector:@selector(engine:extensionDebuggerDetached:)]) {
      [delegate engine:engine extensionDebuggerDetached:sessionID];
    }
  });
}

}  // namespace

void DewInstallExtensionDebuggerHandler(DewEngineCore* engine) {
  g_debuggerEngine = engine;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const DebuggerExports& e = Exports();
    if (!e.setHandler) {
      Log("extension debuggers: engine without patch 0075; sessions aren't reported");
      return;
    }
    e.setHandler(&Attached, &Detached);
    g_reported = YES;
    Log("extension debuggers: every chrome.debugger session is reported (patch 0075)");
  });
}

@implementation DewEngineCore (ExtensionDebuggers)

- (BOOL)reportsExtensionDebuggers {
  return g_reported;
}

- (BOOL)detachExtensionDebugger:(NSInteger)sessionID {
  const DebuggerExports& e = Exports();
  if (!g_reported || !e.detach || g_answering || sessionID <= 0 || sessionID > INT_MAX) {
    return NO;
  }
  return e.detach((int)sessionID);
}

@end
