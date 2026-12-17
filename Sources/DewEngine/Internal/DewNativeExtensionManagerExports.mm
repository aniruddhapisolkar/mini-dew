// Chromium patch 0086's exports (`dew_native_extension_manager_v2`): a profile's extensions listed, watched and managed
// with no hidden chrome://extensions page. DewExtensions.mm (the shared profile) and DewProfileExtensions.mm (separate-
// cookies workspaces) use them when `UseNativeExtensionManager()`; otherwise they keep the hidden page, unchanged.
#import "DewInternal.h"

#include <memory>

#include "DewNativeExtensionManager.h"

using namespace dew;

namespace {

typedef void (*ListDoneFn)(void* context, const char* json);
typedef void (*ChangedFn)(void* context, uint64_t watch, uint64_t generation, int event);
typedef void (*OperationDoneFn)(void* context, int status, const char* error);

struct ManagerExports {
  bool complete = false;
  uint64_t (*list)(const char* profilePath, int timeoutMs, void* context, ListDoneFn done) = nullptr;
  uint64_t (*watch)(const char* profilePath, void* context, ChangedFn changed) = nullptr;
  void (*unwatch)(uint64_t watch) = nullptr;
  uint64_t (*operate)(const char* profilePath, const char* extensionID, int operation, const char* version, int timeoutMs,
                      void* context, OperationDoneFn done) = nullptr;
  void (*cancel)(uint64_t job) = nullptr;
};

const ManagerExports& Exports() {
  static const ManagerExports exports = [] {
    ManagerExports e;
    void* handle = FrameworkImage();
    if (!handle) {
      return e;
    }
    auto marker = (int (*)())EngineExport(handle, extmanager::kMarkerExport);
    e.list = (uint64_t (*)(const char*, int, void*, ListDoneFn))EngineExport(handle, extmanager::kListExport);
    e.watch = (uint64_t (*)(const char*, void*, ChangedFn))EngineExport(handle, extmanager::kWatchExport);
    e.unwatch = (void (*)(uint64_t))EngineExport(handle, extmanager::kUnwatchExport);
    e.operate = (uint64_t (*)(const char*, const char*, int, const char*, int, void*, OperationDoneFn))
        EngineExport(handle, extmanager::kOperateExport);
    e.cancel = (void (*)(uint64_t))EngineExport(handle, extmanager::kCancelExport);
    e.complete = extmanager::ExportsComplete(marker ? marker() : 0, (void*)e.list, (void*)e.watch, (void*)e.unwatch,
                                             (void*)e.operate, (void*)e.cancel);
    if (!e.complete) {
      e = ManagerExports();
    }
    return e;
  }();
  return exports;
}

// The engine answers every started job exactly once (its context released there). Its own deadline
// (extmanager::kEngineDeadlineMs, on its monotonic clock) stops a job from changing anything after it; the app's,
// later (kAppDeadlineSeconds), answers if the engine hasn't and cancels the job too.
constexpr double kAnswerSeconds = extmanager::kAppDeadlineSeconds;

typedef void (^ListDone)(NSString* _Nullable json);
typedef void (^OperationDone)(int status, NSString* _Nullable error);

void OnListDone(void* context, const char* json) {
  ListDone done = (__bridge_transfer ListDone)context;
  done(json ? @(json) : nil);
}

void OnOperationDone(void* context, int status, const char* error) {
  OperationDone done = (__bridge_transfer OperationDone)context;
  done(status, error && *error ? @(error) : nil);
}

NSMutableDictionary<NSNumber*, void (^)(int)>* WatchBlocks() {
  static NSMutableDictionary<NSNumber*, void (^)(int)>* blocks = [NSMutableDictionary dictionary];
  return blocks;
}

void OnChanged(void*, uint64_t watch, uint64_t, int event) {
  void (^changed)(int) = WatchBlocks()[@(watch)];
  if (event == extmanager::kWatchEnded) {
    [WatchBlocks() removeObjectForKey:@(watch)];  // its profile went: no call follows
  }
  if (changed) {
    changed(event);
  }
}

void CancelJob(uint64_t job) {
  if (Exports().cancel) {
    Exports().cancel(job);
  }
}

// Arms the deadline of `call`: past it, the job is canceled and `fail` answers.
void ArmDeadline(std::shared_ptr<extmanager::PendingCall> call, void (^fail)(void)) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAnswerSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    if (call->DeadlinePassed(&CancelJob)) {
      fail();
    }
  });
}

}  // namespace

namespace dew {

bool NativeExtensionManagerExported() {
  return Exports().complete;
}

bool UseNativeExtensionManager() {
  static const bool native = [] {
    const char* optOut = getenv("DEW_ENGINE_NO_NATIVE_EXT_MANAGER");
    const bool exported = NativeExtensionManagerExported();
    const bool use = extmanager::ChooseBackend(exported, optOut) == extmanager::Backend::kNative;
    Log("extensions: %s", use              ? "native manager (patch 0086): no hidden chrome://extensions page"
                          : exported       ? "hidden chrome://extensions page (DEW_ENGINE_NO_NATIVE_EXT_MANAGER)"
                                           : "hidden chrome://extensions page (no patch 0086)");
    return use;
  }();
  return native;
}

void NativeExtensionList(NSString* profilePath, void (^completion)(NSArray<NSDictionary*>* _Nullable items, NSString* _Nullable error)) {
  void (^answer)(NSArray*, NSString*) = [completion copy];
  if (!Exports().list || !profilePath.length) {
    answer(nil, @"no native extension manager");
    return;
  }
  auto call = std::make_shared<extmanager::PendingCall>();
  ListDone done = ^(NSString* json) {
    if (!call->EngineAnswered()) {
      return;
    }
    NSArray* items = extmanager::ItemsFromNativeList(json);
    answer(items, items ? nil : (json ? @"unreadable list" : @"profile gone"));
  };
  void* context = (__bridge_retained void*)[done copy];
  const uint64_t job = Exports().list(profilePath.fileSystemRepresentation, extmanager::kEngineDeadlineMs, context, OnListDone);
  if (!job) {
    (void)(__bridge_transfer ListDone)context;
    call->EngineAnswered();
    answer(nil, @"no such loaded profile");
    return;
  }
  call->Started(job);
  ArmDeadline(call, ^{
    answer(nil, @"no answer from the engine");
  });
}

uint64_t NativeExtensionOperate(NSString* profilePath,
                                NSString* identifier,
                                int operation,
                                NSString* _Nullable version,
                                void (^completion)(int status, NSString* _Nullable error)) {
  void (^answer)(int, NSString*) = [completion copy];
  if (!Exports().operate || !profilePath.length || !identifier.length) {
    answer(extmanager::kOperationNotStarted, @"no native extension manager");
    return 0;
  }
  auto call = std::make_shared<extmanager::PendingCall>();
  OperationDone done = ^(int status, NSString* error) {
    if (call->EngineAnswered()) {
      answer(status, error);
    }
  };
  void* context = (__bridge_retained void*)[done copy];
  const uint64_t job = Exports().operate(profilePath.fileSystemRepresentation, identifier.UTF8String, operation,
                                         version.UTF8String ?: "", extmanager::kEngineDeadlineMs, context,
                                         OnOperationDone);
  if (!job) {
    (void)(__bridge_transfer OperationDone)context;
    call->EngineAnswered();
    answer(extmanager::kOperationNotStarted, @"not started (no such loaded profile, or not an extension id)");
    return 0;
  }
  call->Started(job);
  ArmDeadline(call, ^{
    answer(extmanager::kOperationNotStarted, @"no answer from the engine (canceled)");
  });
  return job;
}

void NativeExtensionCancel(uint64_t job) {
  if (job) {
    CancelJob(job);
  }
}

uint64_t NativeExtensionWatch(NSString* profilePath, void (^changed)(int event)) {
  if (!Exports().watch || !profilePath.length) {
    return 0;
  }
  const uint64_t watch = Exports().watch(profilePath.fileSystemRepresentation, nullptr, OnChanged);
  if (watch) {
    WatchBlocks()[@(watch)] = [changed copy];
  }
  return watch;
}

void NativeExtensionUnwatch(uint64_t watch) {
  if (!watch) {
    return;
  }
  [WatchBlocks() removeObjectForKey:@(watch)];
  if (Exports().unwatch) {
    Exports().unwatch(watch);
  }
}

}  // namespace dew
