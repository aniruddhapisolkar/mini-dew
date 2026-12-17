// Extensions in isolated profiles (workspaces with "separate cookies").
//
// Every isolated profile is its own Chrome profile with its own extension system. The shared profile is the source
// (Dew installs, lists and scopes extensions there); the app tells the engine which of them a workspace should
// have active, and the engine makes that workspace's profile match:
//  - Web Store extensions: a real Web Store install in that profile, made by the engine with no page and no question
//    (patch 0035, `dew_webstore_install_v1`): the store's signed CRX, checked against the shared profile's copy's
//    manifest (Chrome's "loose" check only rejects new permissions, so an older manifest still matches the current
//    CRX), installed as from the store. The copy updates from the store on its own. It isn't made on a hidden Web
//    Store page in that profile: Google's consent page stops that in Europe.
//  - Unpacked extensions: loaded from the same directory, as "Load unpacked" does (patch 0035, `dew_unpacked_load_v1`).
//  - Enable state: active in the workspace (global ∪ workspace scope) → enabled, the other shared ones disabled.
//  - Extensions the shared profile no longer has are uninstalled (only when the shared list is known).
// Extension data (logins, settings, storage) stays per profile by design: e.g. a password manager signs in once per
// separate-cookies workspace.
// Chrome's confirmations (uninstall, re-enable with new permissions) are one at a time: syncs and mirror installs run as
// serialized jobs. Installs ask nothing.
// The list and enable / disable / uninstall / incognito run on a hidden chrome://extensions page of the workspace's
// profile, or, with Chromium patch 0086 (`UseNativeExtensionManager()`), as the engine's own calls with no page.
#import "DewInternal.h"

#include <dlfcn.h>

#include "DewNativeExtensionManager.h"

using namespace dew;

@interface DewProfileExtState : NSObject
@property(nonatomic, strong, nullable) DewBrowser* manager;
@property(nonatomic) BOOL managerReady;
@property(nonatomic, strong) NSMutableArray* managerWaiters;
@property(nonatomic) double quietUntilMs;
@end

@implementation DewProfileExtState
- (instancetype)init {
  if ((self = [super init])) {
    _managerWaiters = [NSMutableArray array];
  }
  return self;
}
@end

static NSMutableDictionary<NSString*, DewProfileExtState*>* g_profileStates;  // "iso:<id>" / "shared" -> state
static NSMutableArray* g_jobs;
static BOOL g_jobRunning = NO;
// Bumped by an account switch: a job of the last account's profiles that ends later doesn't start the next one twice.
static NSInteger g_jobGeneration = 0;

static NSString* const kManagerReadyJS = @"typeof chrome !== 'undefined' && !!chrome.developerPrivate && !!chrome.management";
// `escalated`: Chrome disabled the copy for new permissions (an update from the store, as in the shared profile).
static NSString* const kListJS =
    @"(async () => { const escalated = new Set(); try { for (const m of await chrome.management.getAll()) if "
     "(m.disabledReason === 'permissions_increase') escalated.add(m.id); } catch (e) {} return JSON.stringify((await "
     "chrome.developerPrivate.getExtensionsInfo({includeDisabled: true, includeTerminated: true})).filter(i => i.type === "
     "'EXTENSION').map(i => ({id: i.id, name: i.name, version: i.version, state: i.state, location: i.location, escalated: "
     "escalated.has(i.id) && i.state !== 'ENABLED'}))); })()";

static NSString* StateKey(DewProfileKind kind, NSString* profileID) {
  return kind == DewProfileKindIsolated ? [@"iso:" stringByAppendingString:profileID ?: @"default"] : @"shared";
}

static DewProfileExtState* StateFor(DewProfileKind kind, NSString* profileID) {
  if (!g_profileStates) {
    g_profileStates = [NSMutableDictionary dictionary];
  }
  NSString* key = StateKey(kind, profileID);
  DewProfileExtState* st = g_profileStates[key];
  if (!st) {
    st = [DewProfileExtState new];
    g_profileStates[key] = st;
  }
  return st;
}

// MARK: Serialized jobs

static void RunNextJob(void) {
  if (g_jobRunning || !g_jobs.count) {
    return;
  }
  g_jobRunning = YES;
  void (^job)(void (^)(void)) = g_jobs.firstObject;
  [g_jobs removeObjectAtIndex:0];
  const NSInteger generation = g_jobGeneration;
  job(^{
    if (generation != g_jobGeneration) {
      return;
    }
    g_jobRunning = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
      RunNextJob();
    });
  });
}

static void EnqueueJob(void (^job)(void (^done)(void))) {
  if (!g_jobs) {
    g_jobs = [NSMutableArray array];
  }
  [g_jobs addObject:[job copy]];
  RunNextJob();
}

// Installs into the shared profile (`installWebStoreExtensionInSharedProfile:`) not finished yet: each one's failure, called
// when the account's profile closes under it (its job dropped, or cut off mid-way), so its caller doesn't wait forever.
static NSMutableDictionary<NSNumber*, void (^)(void)>* g_pendingInstallFailures;
static NSInteger g_nextPendingInstall;

void DewForgetProfileExtensionStates(void) {
  // Removals the last account's sync sent and the engine hasn't run: canceled there, before they change anything.
  CancelPendingWorkspaceRemovals();
  g_jobGeneration++;
  g_jobs = nil;
  g_jobRunning = NO;
  g_profileStates = nil;  // their management pages close with every other browser
  NSArray<void (^)(void)>* failures = g_pendingInstallFailures.allValues;
  g_pendingInstallFailures = nil;
  for (void (^fail)(void) in failures) {
    dispatch_async(dispatch_get_main_queue(), fail);
  }
}

/// evaluateJavaScript with the JSON result decoded (string, number, bool, array, dictionary).
static void Eval(DewBrowser* page, NSString* script, BOOL gesture, void (^completion)(id _Nullable value, NSString* _Nullable error)) {
  [page evaluateJavaScript:script
               userGesture:gesture
                completion:^(NSString* json, NSString* error) {
                  id value = json ? [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                                    options:NSJSONReadingFragmentsAllowed
                                                                      error:nil]
                                  : nil;
                  completion(value, error);
                }];
}

static void PollReady(DewBrowser* page, NSString* js, int attempt, int maxAttempts, void (^done)(BOOL ok)) {
  if (!page || page.isClosed) {
    done(NO);
    return;
  }
  Eval(page, js, NO, ^(id value, NSString*) {
    if ([value isKindOfClass:NSNumber.class] && [value boolValue]) {
      done(YES);
      return;
    }
    if (attempt >= maxAttempts) {
      done(NO);
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      PollReady(page, js, attempt + 1, maxAttempts, done);
    });
  });
}

static void RunOps(NSArray<void (^)(void (^)(void))>* ops, NSUInteger index, uint64_t generation,
                   NSMutableArray<NSString*>* report, void (^finish)(void)) {
  if (index >= ops.count) {
    finish();
    return;
  }
  if (generation != ExtensionAccountGeneration()) {
    [report addObject:@"the account changed: stopped remaining sync steps"];
    finish();
    return;
  }
  void (^op)(void (^)(void)) = ops[index];
  op(^{
    dispatch_async(dispatch_get_main_queue(), ^{
      RunOps(ops, index + 1, generation, report, finish);
    });
  });
}

static NSArray<NSDictionary*>* ParseList(id value) {
  if (![value isKindOfClass:NSString.class]) {
    return nil;
  }
  id items = [NSJSONSerialization JSONObjectWithData:[value dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  return [items isKindOfClass:NSArray.class] ? items : nil;
}

// MARK: Installs into a profile (patch 0035)

typedef void (*InstallDoneFn)(void* context, int status, const char* identifier, const char* error);
typedef void (^DewInstallDone)(DewProfileInstallStatus status, NSString* identifier, NSString* error);

struct InstallExports {
  bool (*webstore)(const char* profilePath, const char* identifier, const char* manifest, void* context, InstallDoneFn done) = nullptr;
  bool (*unpacked)(const char* profilePath, const char* directory, void* context, InstallDoneFn done) = nullptr;
};

static const InstallExports& Installs() {
  static const InstallExports exports = [] {
    InstallExports e;
    if (void* handle = FrameworkImage()) {
      e.webstore = (bool (*)(const char*, const char*, const char*, void*, InstallDoneFn))
          dew::EngineExport(handle, "webstore_install_v1");
      e.unpacked = (bool (*)(const char*, const char*, void*, InstallDoneFn))
          dew::EngineExport(handle, "unpacked_load_v1");
    }
    return e;
  }();
  return exports;
}

static NSString* const kNoProfileInstalls = @"this engine can't install extensions itself (no patch 0035)";

/// How long an install into a profile may take before it's answered "timed out": the engine's answer can fail to come
/// (a download stuck in progress, a profile that never got ready) and every extension job waits on it. A late answer is
/// ignored. `DEW_ENGINE_PROFILE_INSTALL_TIMEOUT` (seconds): tests.
static double ProfileInstallTimeoutSeconds() {
  const char* v = getenv("DEW_ENGINE_PROFILE_INSTALL_TIMEOUT");
  const double s = v ? atof(v) : 0;
  return s > 0 ? s : 180;
}

/// `answer` called once: by the first of the engine and the deadline.
static void AnswerOnceWithin(double seconds, void (^answer)(DewProfileInstallStatus, NSString*, NSString*),
                             void (^*out)(DewProfileInstallStatus, NSString*, NSString*)) {
  __block BOOL answered = NO;
  void (^once)(DewProfileInstallStatus, NSString*, NSString*) = ^(DewProfileInstallStatus status, NSString* identifier,
                                                                 NSString* error) {
    if (answered) {
      return;
    }
    answered = YES;
    answer(status, identifier, error);
  };
  *out = [once copy];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    once(DewProfileInstallFailed, @"", [NSString stringWithFormat:@"timed out after %.0f s", seconds]);
  });
}

// The engine's answer, on the main (UI) thread: hands it to the block the call retained.
static void InstallDone(void* context, int status, const char* identifier, const char* error) {
  DewInstallDone done = (__bridge_transfer DewInstallDone)context;
  done((DewProfileInstallStatus)status, identifier ? @(identifier) : @"", error && *error ? @(error) : @"");
}

/// A Web Store install's answer as the store page's call gave it (callers and imports read these): "ok", "already
/// installed", "error:<Chrome's words>" ("error:Manifest file is invalid": the store's version asks for more).
static NSString* StoreResult(DewProfileInstallStatus status, NSString* error) {
  switch (status) {
    case DewProfileInstallInstalled:
      return @"ok";
    case DewProfileInstallAlreadyInstalled:
      return @"already installed";
    case DewProfileInstallProfileGone:
      return @"account closed";
    default:
      return [@"error:" stringByAppendingString:error.length ? error : @"install failed"];
  }
}

// "<profile>/<extension>" → allowed in incognito and active there, as the last allow found it (patch 0052's popups get
// the real private page only then: `IsolatedExtensionAllowedInIncognito`).
static NSMutableDictionary<NSString*, NSNumber*>* g_isolatedIncognito;

// Workspace removals sent to the engine (patch 0086) and not answered yet (extmanager::PendingRemovals).
static extmanager::PendingRemovals g_pendingRemovals;

namespace dew {
void CancelPendingWorkspaceRemovals() {
  for (uint64_t job : g_pendingRemovals.TakeAll()) {
    NativeExtensionCancel(job);
  }
}

void CancelWorkspaceRemovalsBackIn(NSSet<NSString*>* sharedIDs) {
  for (uint64_t job : g_pendingRemovals.TakeBackIn(sharedIDs)) {
    Log("extensions: a workspace removal canceled: its extension is back in the shared profile");
    NativeExtensionCancel(job);
  }
}

bool IsolatedExtensionAllowedInIncognito(NSString* profileID, NSString* identifier) {
  return profileID.length && identifier.length &&
         [g_isolatedIncognito[[NSString stringWithFormat:@"%@/%@", profileID, identifier]] boolValue];
}
}  // namespace dew

@implementation DewEngineCore (ProfileExtensions)

// MARK: Internal pages of a profile

- (DewBrowser*)newInternalPageForKind:(DewProfileKind)kind profileID:(NSString*)profileID {
  DewBrowser* page = [[DewBrowser alloc] initWithEngine:self
                                          profileKind:kind
                                            profileID:profileID
                                       requestContext:[self requestContextForKind:kind profileID:profileID]
                                               active:NO
                                             internal:YES];
  [self registerBrowser:page];
  return page;
}

/// chrome://extensions of an isolated profile (developerPrivate / management), created on demand.
- (void)withIsolatedManager:(NSString*)profileID block:(void (^)(DewBrowser* _Nullable page))block {
  if (self.isQuitting || self.isShutDown) {
    block(nil);
    return;
  }
  DewProfileExtState* st = StateFor(DewProfileKindIsolated, profileID);
  if (st.manager && st.managerReady && !st.manager.isClosed) {
    block(st.manager);
    return;
  }
  [st.managerWaiters addObject:[block copy]];
  if (st.manager && !st.manager.isClosed) {
    return;  // starting
  }
  st.managerReady = NO;
  st.manager = [self newInternalPageForKind:DewProfileKindIsolated profileID:profileID];
  DewBrowser* page = st.manager;
  [self whenProfileReady:DewProfileKindIsolated
               profileID:profileID
                     run:^{
                       if (!page.isClosed) {
                         [page createWithURL:[NSURL URLWithString:@"chrome://extensions/"] extraInfo:nullptr];
                       }
                     }];
  PollReady(page, kManagerReadyJS, 0, 120, ^(BOOL ok) {
    if (st.manager != page) {
      return;
    }
    st.managerReady = ok;
    if (!ok) {
      Log("extensions: chrome://extensions of isolated profile %s not ready", profileID.UTF8String);
    }
    NSArray* waiters = [st.managerWaiters copy];
    [st.managerWaiters removeAllObjects];
    for (void (^w)(DewBrowser*) in waiters) {
      w(ok ? page : nil);
    }
  });
}

/// The loaded profile's folder (the engine finds the profile by it), once the profile is ready; nil when it has none.
- (void)whenProfilePath:(DewProfileKind)kind profileID:(NSString*)profileID run:(void (^)(NSString* _Nullable path))block {
  if (self.isQuitting || self.isShutDown) {
    block(nil);
    return;
  }
  __weak DewEngineCore* weakSelf = self;
  [self whenProfileReady:kind
               profileID:profileID
                     run:^{
                       DewEngineCore* s = weakSelf;
                       CefRefPtr<CefRequestContext> context = s ? [s requestContextForKind:kind profileID:profileID] : nullptr;
                       NSString* path = context ? ToNS(context->GetCachePath()) : nil;
                       block(path.length ? path : nil);
                     }];
}

- (void)profileFolderForKind:(DewProfileKind)kind
                   profileID:(NSString*)profileID
                  completion:(void (^)(NSString* _Nullable path))completion {
  __block BOOL answered = NO;
  void (^once)(NSString*) = [^(NSString* path) {
    if (answered) {
      return;
    }
    answered = YES;
    completion(path);
  } copy];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    once(nil);
  });
  [self whenProfilePath:kind profileID:profileID run:^(NSString* path) {
    once(path);
  }];
}

/// Installs the Web Store extension `identifier` into the profile, with no page and no question (patch 0035): the store's
/// signed CRX, checked against `manifest` (a copy's: the same type, and no permission it doesn't ask for). `completion`
/// gets the patch's status (0: it didn't start), on the main thread, once: Failed "timed out after 180 s" when the
/// engine hasn't answered by then.
- (void)installFromWebStore:(NSString*)identifier
                   manifest:(NSString*)manifest
                  intoProfile:(DewProfileKind)kind
                  profileID:(NSString*)profileID
                 completion:(void (^)(DewProfileInstallStatus status, NSString* error))completion {
  void (^completionCopy)(DewProfileInstallStatus, NSString*) = [completion copy];
  void (^answer)(DewProfileInstallStatus, NSString*, NSString*) = nil;
  AnswerOnceWithin(ProfileInstallTimeoutSeconds(), ^(DewProfileInstallStatus status, NSString*, NSString* error) {
    completionCopy(status, error);
  }, &answer);
  void (^finish)(DewProfileInstallStatus, NSString*) = ^(DewProfileInstallStatus status, NSString* error) {
    answer(status, @"", error);
  };
  if (!Installs().webstore) {
    finish(DewProfileInstallNotStarted, kNoProfileInstalls);
    return;
  }
  NSString* identifierCopy = [identifier copy];
  NSString* manifestCopy = [manifest copy];
  [self whenProfilePath:kind
              profileID:profileID
                    run:^(NSString* path) {
                      if (!path) {
                        finish(DewProfileInstallNotStarted, @"profile not loaded");
                        return;
                      }
                      DewInstallDone done = ^(DewProfileInstallStatus status, NSString*, NSString* error) {
                        finish(status, error);
                      };
                      void* context = (__bridge_retained void*)[done copy];
                      if (!Installs().webstore(path.fileSystemRepresentation, identifierCopy.UTF8String, manifestCopy.UTF8String,
                                               context, InstallDone)) {
                        (void)(__bridge_transfer DewInstallDone)context;
                        finish(DewProfileInstallNotStarted, @"not started (no such profile, or the manifest has no name)");
                        return;
                      }
                      Log("extensions: installing %s from the Web Store into %s, directly", identifierCopy.UTF8String,
                          path.lastPathComponent.UTF8String);
                    }];
}

/// Loads the unpacked extension in `directory` into the profile, as "Load unpacked" does (patch 0035). `completion` gets
/// the patch's status (0: it didn't start) and the id the folder gave.
- (void)loadUnpackedAt:(NSString*)directory
           intoProfile:(DewProfileKind)kind
             profileID:(NSString*)profileID
            completion:(void (^)(DewProfileInstallStatus status, NSString* identifier, NSString* error))completion {
  void (^finish)(DewProfileInstallStatus, NSString*, NSString*) = nil;
  AnswerOnceWithin(ProfileInstallTimeoutSeconds(), [completion copy], &finish);
  if (!Installs().unpacked) {
    finish(DewProfileInstallNotStarted, @"", kNoProfileInstalls);
    return;
  }
  NSString* directoryCopy = [directory copy];
  [self whenProfilePath:kind
              profileID:profileID
                    run:^(NSString* path) {
                      if (!path) {
                        finish(DewProfileInstallNotStarted, @"", @"profile not loaded");
                        return;
                      }
                      DewInstallDone done = ^(DewProfileInstallStatus status, NSString* identifier, NSString* error) {
                        finish(status, identifier, error);
                      };
                      void* context = (__bridge_retained void*)[done copy];
                      if (!Installs().unpacked(path.fileSystemRepresentation, directoryCopy.fileSystemRepresentation, context,
                                               InstallDone)) {
                        (void)(__bridge_transfer DewInstallDone)context;
                        finish(DewProfileInstallNotStarted, @"", @"not started (no such profile)");
                      }
                    }];
}

- (void)closeInternalPagesForKind:(DewProfileKind)kind profileID:(NSString*)profileID {
  DewProfileExtState* st = StateFor(kind, profileID);
  if (st.manager) {
    [st.manager close:YES];
    st.manager = nil;
    st.managerReady = NO;
  }
}

// MARK: Listing

/// A patch 0086 operation in the workspace's profile; `completion` once, with the hidden page's result words: "ok" or
/// "error:<why>".
- (void)isolated:(NSString*)profileID
     nativeOperation:(int)operation
           extension:(NSString*)identifier
             version:(nullable NSString*)version
          completion:(void (^)(int status, NSString* result))completion {
  void (^done)(int, NSString*) = [completion copy];
  const uint64_t generation = ExtensionAccountGeneration();
  __weak DewEngineCore* weakSelf = self;
  [self profileFolderForKind:DewProfileKindIsolated
                   profileID:profileID
                  completion:^(NSString* path) {
                    DewEngineCore* s0 = weakSelf;
                    if (!s0 || !path ||
                        !extmanager::ListReplyIsCurrent(generation, ExtensionAccountGeneration(), path,
                                                        [s0 currentFolderOfIsolatedProfile:profileID])) {
                      done(extmanager::kOperationCancelled, path ? @"error:the account changed" : @"error:profile not loaded");
                      return;
                    }
                    // A removal is tracked until it answers: an account switch or the extension back in the shared
                    // profile cancels it in the engine before it runs (CancelPendingWorkspaceRemovals and
                    // CancelWorkspaceRemovalsBackIn).
                    __block uint64_t job = 0;
                    job = NativeExtensionOperate(path, identifier, operation, version, ^(int status, NSString* error) {
                      g_pendingRemovals.Remove(job);
                      DewEngineCore* s1 = weakSelf;
                      if (!s1 || !extmanager::ListReplyIsCurrent(generation, ExtensionAccountGeneration(), path,
                                                                 [s1 currentFolderOfIsolatedProfile:profileID])) {
                        done(extmanager::kOperationCancelled, @"error:the account changed");
                        return;
                      }
                      NSString* failure = extmanager::OperationError(status, error);
                      done(status, failure ? [@"error:" stringByAppendingString:failure] : @"ok");
                    });
                    if (operation == extmanager::kUninstall) {
                      g_pendingRemovals.Add(job, identifier);
                    }
                  }];
}

/// The workspace profile's folder now (nil when it has none loaded): a list reply is used only while it's the same.
- (nullable NSString*)currentFolderOfIsolatedProfile:(NSString*)profileID {
  CefRefPtr<CefRequestContext> context = [self requestContextForKind:DewProfileKindIsolated profileID:profileID];
  NSString* path = context ? ToNS(context->GetCachePath()) : nil;
  return path.length ? path : nil;
}

/// The workspace's extensions. A reply that comes after an account switch, or for a folder that isn't the workspace's
/// any more, is dropped ("the account changed"), as the shared profile's are (extmanager::ListReplyIsCurrent).
- (void)listIsolated:(NSString*)profileID completion:(void (^)(NSArray<NSDictionary*>* _Nullable items, NSString* _Nullable error))completion {
  void (^done)(NSArray*, NSString*) = [completion copy];
  const uint64_t generation = ExtensionAccountGeneration();
  __weak DewEngineCore* weakSelf = self;
  if (UseNativeExtensionManager()) {
    [self profileFolderForKind:DewProfileKindIsolated
                     profileID:profileID
                    completion:^(NSString* path) {
                      if (!path || generation != ExtensionAccountGeneration()) {
                        done(nil, path ? @"the account changed" : @"profile not loaded");
                        return;
                      }
                      NativeExtensionList(path, ^(NSArray<NSDictionary*>* items, NSString* error) {
                        if (!extmanager::ListReplyIsCurrent(generation, ExtensionAccountGeneration(), path,
                                                            [weakSelf currentFolderOfIsolatedProfile:profileID])) {
                          done(nil, @"the account changed");
                          return;
                        }
                        done(items, error);
                      });
                    }];
    return;
  }
  [self withIsolatedManager:profileID
                      block:^(DewBrowser* page) {
                        if (!page) {
                          done(nil, @"management page not ready");
                          return;
                        }
                        Eval(page, kListJS, NO, ^(id value, NSString* error) {
                          if (generation != ExtensionAccountGeneration()) {
                            done(nil, @"the account changed");
                            return;
                          }
                          NSArray* items = ParseList(value);
                          done(items, items ? nil : (error ?: @"list failed"));
                        });
                      }];
}

- (void)extensionsOfIsolatedProfile:(NSString*)profileID
                         completion:(void (^)(NSArray<DewExtensionInfo*>* _Nullable list, NSString* _Nullable error))completion {
  [self listIsolated:profileID
          completion:^(NSArray<NSDictionary*>* items, NSString* error) {
            if (!items) {
              completion(nil, error);
              return;
            }
            NSMutableArray* list = [NSMutableArray array];
            for (NSDictionary* i in items) {
              DewExtensionInfo* info = [DewExtensionInfo new];
              info.identifier = i[@"id"] ?: @"";
              info.name = i[@"name"] ?: info.identifier;
              info.version = i[@"version"] ?: @"";
              info.extensionDescription = @"";
              info.enabled = [i[@"state"] isEqualToString:@"ENABLED"];
              info.unpacked = [i[@"location"] isEqualToString:@"UNPACKED"];
              info.permissions = @[];
              info.needsPermissionApproval = [i[@"escalated"] boolValue];
              [list addObject:info];
            }
            completion(list, nil);
          }];
}

/// Polls the isolated profile's list until `identifier` is (not) installed.
- (void)waitIsolated:(NSString*)profileID
           extension:(NSString*)identifier
           installed:(BOOL)installed
            deadline:(double)deadlineMs
          completion:(void (^)(BOOL ok, NSDictionary* _Nullable item))completion {
  __weak DewEngineCore* weakSelf = self;
  [self listIsolated:profileID
          completion:^(NSArray<NSDictionary*>* items, NSString*) {
            NSDictionary* item = nil;
            for (NSDictionary* i in items) {
              if ([i[@"id"] isEqualToString:identifier]) {
                item = i;
              }
            }
            if (items && (item != nil) == installed) {
              completion(YES, item);
              return;
            }
            if (NowMs() > deadlineMs || !weakSelf) {
              completion(NO, item);
              return;
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
              [weakSelf waitIsolated:profileID extension:identifier installed:installed deadline:deadlineMs completion:completion];
            });
          }];
}

// MARK: Operations

- (void)isolated:(NSString*)profileID
    installFromStore:(DewExtensionInfo*)src
              report:(NSMutableArray<NSString*>*)report
                next:(void (^)(void))next {
  NSString* dir = [self installedDirectoryOfExtension:src.identifier];
  NSString* manifest = dir ? [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]
                                                       encoding:NSUTF8StringEncoding
                                                          error:nil]
                           : nil;
  if (!manifest.length) {
    [report addObject:[NSString stringWithFormat:@"install %@ (%@): no manifest in the shared profile", src.name, src.identifier]];
    next();
    return;
  }
  DewProfileExtState* st = StateFor(DewProfileKindIsolated, profileID);
  st.quietUntilMs = NowMs() + 120000;
  double t0 = NowMs();
  [self installFromWebStore:src.identifier
                   manifest:manifest
                intoProfile:DewProfileKindIsolated
                  profileID:profileID
                 completion:^(DewProfileInstallStatus status, NSString* error) {
                   const BOOL got = status == DewProfileInstallInstalled || status == DewProfileInstallAlreadyInstalled;
                   st.quietUntilMs = NowMs() + (got ? 8000 : 5000);  // welcome tabs open right after the install
                   [report addObject:[NSString stringWithFormat:@"install %@ (%@) from the Web Store, directly: %@ (%.0f ms)", src.name,
                                                                src.identifier,
                                                                status == DewProfileInstallInstalled          ? @"installed"
                                                                : status == DewProfileInstallAlreadyInstalled ? @"already installed"
                                                                                              : [@"not installed: " stringByAppendingString:error],
                                                                NowMs() - t0]];
                   next();
                 }];
}

- (void)isolated:(NSString*)profileID
    loadUnpacked:(DewExtensionInfo*)src
          report:(NSMutableArray<NSString*>*)report
            next:(void (^)(void))next {
  NSString* dir = [self installedDirectoryOfExtension:src.identifier];
  if (!dir.length) {
    [report addObject:[NSString stringWithFormat:@"load unpacked %@: directory unknown", src.name]];
    next();
    return;
  }
  [self loadUnpackedAt:dir
           intoProfile:DewProfileKindIsolated
             profileID:profileID
            completion:^(DewProfileInstallStatus status, NSString* loaded, NSString* error) {
              [report addObject:[NSString stringWithFormat:@"load unpacked %@ (%@) from %@: %@", src.name, src.identifier, dir,
                                                           status == DewProfileInstallInstalled && [loaded isEqualToString:src.identifier]
                                                               ? @"loaded"
                                                               : [NSString stringWithFormat:@"FAILED id=%@ err=%@", loaded, error]]];
              next();
            }];
}

- (void)isolated:(NSString*)profileID
       setEnabled:(BOOL)enabled
        extension:(NSString*)identifier
             name:(NSString*)name
           report:(NSMutableArray<NSString*>*)report
             next:(void (^)(void))next {
  [self isolated:profileID
                   setEnabled:enabled
      acceptingNewPermissions:NO
                      version:nil
                    extension:identifier
                         name:name
                       report:report
                         next:next];
}

/// `acceptingNewPermissions`: the copy is disabled for new permissions the user accepted in Dew (for the shared copy, at
/// the same version): Chrome's re-enable confirmation is answered like the uninstall one. `version`: the copy's version
/// the sync compared with the accepted one; a copy that updated since (the job waited in the queue) is refused.
- (void)isolated:(NSString*)profileID
                 setEnabled:(BOOL)enabled
    acceptingNewPermissions:(BOOL)accepting
                    version:(nullable NSString*)version
                  extension:(NSString*)identifier
                       name:(NSString*)name
                     report:(NSMutableArray<NSString*>*)report
                       next:(void (^)(void))next {
  NSString* action = accepting ? @"enable with the accepted permissions" : enabled ? @"enable" : @"disable";
  if (UseNativeExtensionManager()) {
    __weak DewEngineCore* weakSelf = self;
    [self isolated:profileID
        nativeOperation:accepting ? extmanager::kAcceptPermissions : enabled ? extmanager::kEnable : extmanager::kDisable
              extension:identifier
                version:accepting ? version : nil
             completion:^(int status, NSString* result) {
               if (status == extmanager::kOperationNeedsPage && weakSelf) {
                 // A supervised profile's approval flow: the page's call, version-checked first (closed with the
                 // sync's other internal pages).
                 [weakSelf isolated:profileID
                     pageSetEnabled:enabled
                          accepting:accepting
                            version:version
                          extension:identifier
                               name:name
                             report:report
                               next:next];
                 return;
               }
               [report addObject:[NSString stringWithFormat:@"%@ %@ (%@): %@", action, name, identifier, result]];
               next();
             }];
    return;
  }
  [self isolated:profileID
      pageSetEnabled:enabled
           accepting:accepting
             version:version
           extension:identifier
                name:name
              report:report
                next:next];
}

/// On the workspace profile's hidden page. Accepting: the page is opened first, then the copy's version is checked
/// immediately before running (Chrome grants what it asks for when it runs), staying on the same account throughout.
- (void)isolated:(NSString*)profileID
    pageSetEnabled:(BOOL)enabled
         accepting:(BOOL)accepting
           version:(nullable NSString*)version
         extension:(NSString*)identifier
              name:(NSString*)name
            report:(NSMutableArray<NSString*>*)report
              next:(void (^)(void))next {
  NSString* action = accepting ? @"enable with the accepted permissions" : enabled ? @"enable" : @"disable";
  if (accepting && !version.length) {
    [report addObject:[NSString stringWithFormat:@"keep %@ (%@) off: no bound version", name, identifier]];
    next();
    return;
  }
  const uint64_t generation = ExtensionAccountGeneration();
  __weak DewEngineCore* weakSelf = self;
  [self withIsolatedManager:profileID
                      block:^(DewBrowser* page) {
                        DewEngineCore* s0 = weakSelf;
                        if (!s0 || !page || generation != ExtensionAccountGeneration()) {
                          [report addObject:[NSString stringWithFormat:@"%@ %@: %@", action, name,
                                                                       generation != ExtensionAccountGeneration()
                                                                           ? @"the account changed"
                                                                           : @"management page not ready"]];
                          next();
                          return;
                        }
                        NSString* js = [NSString stringWithFormat:@"chrome.management.setEnabled(%@, %@).then(() => 'ok', e => 'error:' + e.message)",
                                                                  DewJSONStringLiteral(identifier), enabled ? @"true" : @"false"];
                        void (^run)(void) = ^{
                          if (accepting && DewEngineAsksExtensionPrompts()) {
                            // Chrome asks Dew instead of its dialog (patch 0032): yes for exactly this re-enable.
                            DewExpectChromeExtensionPrompt(page, @"reenable", identifier, 15);
                          } else if (accepting) {
                            // Without the patch Chrome's own dialog asks, a sheet of the page's ghost: ordered in for it.
                            [page setGhostOnScreenForDialogs:YES];
                          }
                          Eval(page, js, YES, ^(id value, NSString* error) {
                            if (accepting) {
                              [page setGhostOnScreenForDialogs:NO];
                            }
                            [report addObject:[NSString stringWithFormat:@"%@ %@ (%@): %@", action, name, identifier,
                                                                         [value isKindOfClass:NSString.class] ? value : (error ?: @"?")]];
                            next();
                          });
                        };
                        if (!accepting) {
                          run();
                          return;
                        }
                        [s0 listIsolated:profileID
                              completion:^(NSArray<NSDictionary*>* items, NSString* error) {
                                if (!weakSelf || generation != ExtensionAccountGeneration()) {
                                  [report addObject:[NSString stringWithFormat:@"keep %@ (%@) off: the account changed", name, identifier]];
                                  next();
                                  return;
                                }
                                NSDictionary* item = nil;
                                for (NSDictionary* i in items) {
                                  if ([i[@"id"] isEqual:identifier]) {
                                    item = i;
                                  }
                                }
                                if (!items || ![item[@"version"] isEqual:version]) {
                                  [report addObject:[NSString stringWithFormat:@"keep %@ (%@) off: its version changed (%@ accepted, %@ now)", name,
                                                                               identifier, version, item[@"version"] ?: error ?: @"gone"]];
                                  next();
                                  return;
                                }
                                run();
                              }];
                      }];
}

- (void)isolated:(NSString*)profileID
        uninstall:(NSString*)identifier
             name:(NSString*)name
           report:(NSMutableArray<NSString*>*)report
             next:(void (^)(void))next {
  __weak DewEngineCore* weakSelf = self;
  if (UseNativeExtensionManager()) {
    // Dew decided (gone from the shared profile): the engine uninstalls after Chrome's policy checks, with no dialog,
    // and checks the shared profile (its folder passed along) in the same UI-thread task as the removal, so a reinstall
    // there in the meantime wins.
    [self isolated:profileID
        nativeOperation:extmanager::kUninstall
              extension:identifier
                version:[self sharedProfilePath]
             completion:^(int status, NSString* result) {
               if (status == extmanager::kOperationCancelled) {
                 [report addObject:[NSString stringWithFormat:@"keep %@ (%@): its removal was canceled (the account changed, or "
                                                              "it's back in the shared profile)", name, identifier]];
                 next();
                 return;
               }
               [weakSelf waitIsolated:profileID
                            extension:identifier
                            installed:NO
                             deadline:NowMs() + 10000
                           completion:^(BOOL ok, NSDictionary*) {
                             if (ok) {
                               [weakSelf forgetMediaSettingsOfExtension:identifier profile:DewProfileKindIsolated profileID:profileID];
                             }
                             [report addObject:[NSString stringWithFormat:@"uninstall %@ (%@, gone from the shared profile): %@ (%@)",
                                                                          name, identifier, ok ? @"removed" : @"STILL INSTALLED", result]];
                             next();
                           }];
             }];
    return;
  }
  [self withIsolatedManager:profileID
                      block:^(DewBrowser* page) {
                        if (!page) {
                          [report addObject:[NSString stringWithFormat:@"uninstall %@: management page not ready", name]];
                          next();
                          return;
                        }
                        {
                          // Chrome confirms uninstalls from its WebUI; Dew already decided: with patch 0032 Chrome's
                          // question for exactly this removal is answered yes. Without it Chrome's own dialog asks.
                          [page setGhostOnScreenForDialogs:YES];
                          DewExpectChromeExtensionPrompt(page, @"uninstall", identifier, 15);
                          NSString* js = [NSString stringWithFormat:@"chrome.management.uninstall(%@, {showConfirmDialog: true}).then(() => "
                                                                     "'ok', e => 'error:' + e.message)",
                                                                    DewJSONStringLiteral(identifier)];
                          Eval(page, js, YES, ^(id value, NSString* error) {
                            [page setGhostOnScreenForDialogs:NO];
                            [weakSelf waitIsolated:profileID
                                         extension:identifier
                                         installed:NO
                                          deadline:NowMs() + 10000
                                        completion:^(BOOL ok, NSDictionary*) {
                                          if (ok) {
                                            [weakSelf forgetMediaSettingsOfExtension:identifier
                                                                             profile:DewProfileKindIsolated
                                                                           profileID:profileID];
                                          }
                                          [report addObject:[NSString stringWithFormat:@"uninstall %@ (%@, gone from the shared profile): %@ (%@)",
                                                                                       name, identifier, ok ? @"removed" : @"STILL INSTALLED",
                                                                                       [value isKindOfClass:NSString.class] ? value : (error ?: @"?")]];
                                          next();
                                        }];
                          });
                        }
                      }];
}

// MARK: Sync

- (void)syncExtensionsOfIsolatedProfile:(NSString*)profileID
                              activeIDs:(NSSet<NSString*>*)activeIDs
                             completion:(void (^)(NSArray<NSString*>* report))completion {
  NSSet* active = [activeIDs copy] ?: [NSSet set];
  void (^finish)(NSArray*) = [completion copy];
  __weak DewEngineCore* weakSelf = self;
  EnqueueJob(^(void (^done)(void)) {
    DewEngineCore* s = weakSelf;
    if (!s || s.isQuitting || s.isShutDown) {
      finish(@[ @"engine shutting down" ]);
      done();
      return;
    }
    [s runSyncOfIsolatedProfile:profileID
                         active:active
                     completion:^(NSArray* report) {
                       for (NSString* line in report) {
                         Log("extension sync %s: %s", profileID.UTF8String, line.UTF8String);
                       }
                       finish(report);
                       done();
                     }];
  });
}

- (void)runSyncOfIsolatedProfile:(NSString*)profileID active:(NSSet<NSString*>*)active completion:(void (^)(NSArray* report))completion {
  NSMutableArray<NSString*>* report = [NSMutableArray array];
  __weak DewEngineCore* weakSelf = self;
  // Removals need a shared list read for this account during this sync (extmanager::SyncMayRemove): a reply from
  // before an account switch, or no fresh list at all, removes nothing.
  const uint64_t generation = ExtensionAccountGeneration();
  const uint64_t serial = SharedExtensionListSerial();
  void (^finish)(void) = ^{
    // Forget already closed the previous account's isolated pages; never close the next account's page on a late exit.
    if (generation == ExtensionAccountGeneration()) {
      [weakSelf closeInternalPagesForKind:DewProfileKindIsolated profileID:profileID];
    }
    completion(report);
  };
  [self refreshExtensionsWithCompletion:^{
    DewEngineCore* s = weakSelf;
    if (!s) {
      completion(report);
      return;
    }
    if (generation != ExtensionAccountGeneration()) {
      [report addObject:@"the account changed: nothing changed"];
      completion(report);
      return;
    }
    if (!s.sharedExtensionListValid) {
      [report addObject:@"shared profile's extension list unavailable: nothing changed"];
      completion(report);
      return;
    }
    NSMutableDictionary<NSString*, DewExtensionInfo*>* shared = [NSMutableDictionary dictionary];
    for (DewExtensionInfo* e in s.installedExtensions) {
      shared[e.identifier] = e;
    }
    // Read with the snapshot, never later: removals are decided on exactly this list.
    const BOOL mayRemove = extmanager::SyncMayRemove(generation, ExtensionAccountGeneration(), serial,
                                                     SharedExtensionListSerial());
    [s listIsolated:profileID
         completion:^(NSArray<NSDictionary*>* items, NSString* error) {
           DewEngineCore* s2 = weakSelf;
           if (!s2 || !items) {
             [report addObject:[NSString stringWithFormat:@"isolated profile's extension list unavailable (%@): nothing changed", error]];
             finish();
             return;
           }
           NSMutableDictionary<NSString*, NSDictionary*>* mine = [NSMutableDictionary dictionary];
           for (NSDictionary* i in items) {
             if ([i[@"id"] isKindOfClass:NSString.class]) {
               mine[i[@"id"]] = i;
             }
           }
           if (generation != ExtensionAccountGeneration()) {
             [report addObject:@"the account changed: nothing changed"];
             finish();
             return;
           }
           NSMutableArray<void (^)(void (^)(void))>* ops = [NSMutableArray array];
           // 1. Gone from the shared profile → uninstall (only copies Dew can have made: store / unpacked).
           for (NSString* identifier in [mine.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
             NSDictionary* i = mine[identifier];
             NSString* location = i[@"location"];
             if (!shared[identifier] && ([location isEqualToString:@"FROM_STORE"] || [location isEqualToString:@"UNPACKED"])) {
               NSString* name = i[@"name"] ?: identifier;
               if (!mayRemove) {
                 [report addObject:[NSString stringWithFormat:@"keep %@ (%@): no fresh shared list for this account to remove it on",
                                                              name, identifier]];
                 continue;
               }
               [ops addObject:^(void (^next)(void)) {
                 // Each removal re-checks right before it: an account switch while earlier steps ran stops it, and an
                 // extension back in the shared profile by now is kept.
                 DewEngineCore* s3 = weakSelf;
                 if (!s3 || !extmanager::RemovalStillWanted(generation, ExtensionAccountGeneration(),
                                                            [s3 extensionWithIdentifier:identifier] != nil)) {
                   [report addObject:[NSString stringWithFormat:@"keep %@ (%@): %@", name, identifier,
                                                                generation != ExtensionAccountGeneration()
                                                                    ? @"the account changed"
                                                                    : @"back in the shared profile"]];
                   next();
                   return;
                 }
                 [weakSelf isolated:profileID uninstall:identifier name:name report:report next:next];
               }];
             }
           }
           // 2. Active in the workspace: install what's missing, enable what's disabled.
           for (NSString* identifier in [active.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
             DewExtensionInfo* src = shared[identifier];
             if (!src) {
               continue;
             }
             NSDictionary* i = mine[identifier];
             if (!i) {
               NSString* location = [s2 installLocationOfExtension:identifier];
               if (src.unpacked) {
                 [ops addObject:^(void (^next)(void)) {
                   [weakSelf isolated:profileID loadUnpacked:src report:report next:next];
                 }];
               } else if ([location isEqualToString:@"FROM_STORE"]) {
                 [ops addObject:^(void (^next)(void)) {
                   [weakSelf isolated:profileID installFromStore:src report:report next:next];
                 }];
               } else {
                 [report addObject:[NSString stringWithFormat:@"skip %@ (%@): installed as %@, neither Web Store nor unpacked",
                                                              src.name, identifier, location ?: @"?"]];
               }
             } else if ([i[@"escalated"] boolValue]) {
               // Its copy updated to a version asking for more: enabled only once the user accepted that version's
               // permissions in Dew (the shared copy enabled, or disabled by Dew's scope, at that version; Chrome's
               // re-enable dialog is then answered). Else it stays off until they do: Chrome would ask here.
               NSString* version = [i[@"version"] isKindOfClass:NSString.class] ? i[@"version"] : @"";
               if (!src.needsPermissionApproval && [src.version isEqualToString:version]) {
                 [ops addObject:^(void (^next)(void)) {
                   [weakSelf isolated:profileID
                                   setEnabled:YES
                      acceptingNewPermissions:YES
                                      version:version
                                    extension:identifier
                                         name:src.name
                                       report:report
                                         next:next];
                 }];
               } else {
                 [report addObject:[NSString stringWithFormat:@"keep %@ (%@) off: version %@ asks for new permissions (shared %@%@)",
                                                              src.name, identifier, version, src.version,
                                                              src.needsPermissionApproval ? @", not accepted yet" : @""]];
               }
             } else if (![i[@"state"] isEqualToString:@"ENABLED"]) {
               [ops addObject:^(void (^next)(void)) {
                 [weakSelf isolated:profileID setEnabled:YES extension:identifier name:src.name report:report next:next];
               }];
             }
           }
           // 3. Not active in the workspace: disable its copy.
           for (NSString* identifier in [mine.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
             NSDictionary* i = mine[identifier];
             if (shared[identifier] && ![active containsObject:identifier] && [i[@"state"] isEqualToString:@"ENABLED"]) {
               NSString* name = shared[identifier].name;
               [ops addObject:^(void (^next)(void)) {
                 [weakSelf isolated:profileID setEnabled:NO extension:identifier name:name report:report next:next];
               }];
             }
           }
           if (!ops.count) {
             [report addObject:[NSString stringWithFormat:@"in sync (%lu active, %lu installed)", (unsigned long)active.count,
                                                          (unsigned long)mine.count]];
           }
           RunOps(ops, 0, generation, report, finish);
         }];
  }];
}

- (BOOL)isIsolatedProfileSyncQuiet:(NSString*)profileID {
  DewProfileExtState* st = g_profileStates[StateKey(DewProfileKindIsolated, profileID)];
  return st && NowMs() < st.quietUntilMs;
}

// MARK: Mirror install into the shared profile

- (void)allowExtensionInIncognito:(NSString*)identifier
                inIsolatedProfile:(NSString*)profileID
                       completion:(void (^)(BOOL changed))completion {
  if (!g_isolatedIncognito) {
    g_isolatedIncognito = [NSMutableDictionary dictionary];
  }
  NSString* key = [NSString stringWithFormat:@"%@/%@", profileID, identifier];
  g_isolatedIncognito[key] = @NO;  // until this allow says otherwise
  if (getenv("DEW_ENGINE_NO_INCOGNITO_EXTENSIONS")) {
    completion(NO);
    return;
  }
  if (UseNativeExtensionManager()) {
    // Nothing when not changeable or already allowed; else allowed, and the engine waits for Chrome's reload (≤ 5 s).
    // Active: allowed and, after a reload, enabled again (the list after it says).
    __weak DewEngineCore* weakSelf = self;
    void (^done)(BOOL) = [completion copy];
    [self isolated:profileID
        nativeOperation:extmanager::kIncognitoOn
              extension:identifier
                version:nil
             completion:^(int status, NSString* result) {
               const BOOL changed = status == extmanager::kOperationDone || status == extmanager::kOperationNotBack;
               [weakSelf listIsolated:profileID
                           completion:^(NSArray<NSDictionary*>* items, NSString*) {
                             NSDictionary* item = nil;
                             for (NSDictionary* i in items) {
                               if ([i[@"id"] isEqual:identifier]) {
                                 item = i;
                               }
                             }
                             const BOOL allowed = [item[@"incognito"] isKindOfClass:NSNumber.class] && [item[@"incognito"] intValue] == 1;
                             const BOOL active = allowed && (!changed || [item[@"state"] isEqual:@"ENABLED"]);
                             g_isolatedIncognito[key] = @(active);
                             if (changed || ![result isEqualToString:@"ok"]) {
                               Log("extensions: %s allowed in incognito in isolated profile %s (opened on a private page): %s%s%s",
                                   identifier.UTF8String, profileID.UTF8String, changed ? "reloaded" : result.UTF8String,
                                   status == extmanager::kOperationNotBack ? ", not back" : "", active ? "" : ", not active");
                             }
                             done(changed);
                           }];
             }];
    return;
  }
  // One script: allowed and active already ('active'), or not changeable ('unchangeable') → nothing; else allow it and
  // wait for Chrome's reload (≤ 5 s), then say whether it's active ('reloaded in N ms', ', not active' when it isn't).
  NSString* script = [NSString
      stringWithFormat:@"(async () => { const id = %@; const find = async () => (await chrome.developerPrivate.getExtensionsInfo("
                        "{includeDisabled: true, includeTerminated: true})).find(i => i.id === id); const i = await find(); "
                        "if (!i || !i.incognitoAccess || !i.incognitoAccess.isEnabled) return 'unchangeable'; "
                        "if (i.incognitoAccess.isActive) return 'active'; "
                        "await chrome.developerPrivate.updateExtensionConfiguration({extensionId: id, incognitoAccess: true}); "
                        "const t0 = Date.now(); let j = null; let back = false; do { await new Promise(r => setTimeout(r, 100)); "
                        "j = await find(); back = !!j && j.state === 'ENABLED'; } while (!back && Date.now() - t0 < 5000); "
                        "const on = back && !!j.incognitoAccess && j.incognitoAccess.isActive; "
                        "return 'reloaded in ' + (Date.now() - t0) + ' ms' + (on ? '' : ', not active'); })()",
                       DewJSONStringLiteral(identifier)];
  [self withIsolatedManager:profileID
                      block:^(DewBrowser* _Nullable page) {
                        if (!page) {
                          completion(NO);
                          return;
                        }
                        Eval(page, script, NO, ^(id value, NSString* error) {
                          NSString* result = [value isKindOfClass:NSString.class] ? value : nil;
                          BOOL changed = [result hasPrefix:@"reloaded"];
                          const BOOL active = [result isEqualToString:@"active"] || (changed && ![result containsString:@"not active"]);
                          g_isolatedIncognito[key] = @(active);
                          if (changed || error) {
                            Log("extensions: %s allowed in incognito in isolated profile %s (opened on a private page): %s%s",
                                identifier.UTF8String, profileID.UTF8String, result.UTF8String ?: "", error.UTF8String ?: "");
                          }
                          completion(changed);
                        });
                      }];
}

- (void)mirrorWebStoreInstallToSharedProfile:(NSString*)identifier
                                    manifest:(NSString*)manifest
                                        name:(NSString*)name
                                 fromProfile:(NSString*)profileID {
  __weak DewEngineCore* weakSelf = self;
  NSString* manifestCopy = [manifest copy];
  // The isolated profile has it without a sync: its next sync runs even when it asks for what the last one did
  // (before the shared list changes, so the sync that change starts sees it).
  void (^profileChanged)(void) = ^{
    DewEngineCore* s = weakSelf;
    id<DewEngineDelegate> delegate = s.delegate;
    if (s && [delegate respondsToSelector:@selector(engine:isolatedProfileExtensionsChangedByPage:)]) {
      [delegate engine:s isolatedProfileExtensionsChangedByPage:profileID];
    }
  };
  EnqueueJob(^(void (^done)(void)) {
    DewEngineCore* s = weakSelf;
    if (!s || s.isQuitting || s.isShutDown) {
      done();
      return;
    }
    [s refreshExtensionsWithCompletion:^{
      DewEngineCore* s2 = weakSelf;
      if (!s2 || [s2 extensionWithIdentifier:identifier]) {
        profileChanged();
        done();  // already in the shared profile
        return;
      }
      double t0 = NowMs();
      [s2 suppressPostInstallTabsFor:60];
      [s2 installFromWebStore:identifier
                     manifest:manifestCopy
                  intoProfile:DewProfileKindShared
                    profileID:nil
                   completion:^(DewProfileInstallStatus status, NSString* error) {
                     Log("extensions: mirror install of %s (installed in isolated profile %s) into the shared profile: %s (%.0f ms)",
                         identifier.UTF8String, profileID.UTF8String, StoreResult(status, error).UTF8String, NowMs() - t0);
                     profileChanged();
                     [weakSelf refreshExtensionsWithCompletion:^{
                       DewEngineCore* s3 = weakSelf;
                       [s3.delegate engineExtensionsDidChange:s3];
                       done();
                     }];
                   }];
    }];
  });
}

// MARK: Install from a private page

- (void)installWebStoreExtensionInSharedProfile:(NSString*)identifier
                                       manifest:(NSString*)manifest
                                           name:(NSString*)name
                                     completion:(void (^)(BOOL installed, NSString* result))completion {
  __weak DewEngineCore* weakSelf = self;
  NSString* manifestCopy = [manifest copy];
  void (^completionCopy)(BOOL, NSString*) = [completion copy];
  // Called once: by the job, or with "account closed" when the account's profile closes first.
  NSNumber* token = @(++g_nextPendingInstall);
  __block BOOL answered = NO;
  void (^finish)(BOOL, NSString*) = ^(BOOL installed, NSString* result) {
    if (answered) {
      return;
    }
    answered = YES;
    [g_pendingInstallFailures removeObjectForKey:token];
    completionCopy(installed, result);
  };
  if (!g_pendingInstallFailures) {
    g_pendingInstallFailures = [NSMutableDictionary dictionary];
  }
  g_pendingInstallFailures[token] = ^{
    Log("extensions: install of %s into the shared profile: the account's profile closed first", identifier.UTF8String);
    finish(NO, @"account closed");
  };
  EnqueueJob(^(void (^done)(void)) {
    DewEngineCore* s = weakSelf;
    if (!s || s.isQuitting || s.isShutDown) {
      finish(NO, @"quitting");
      done();
      return;
    }
    [s refreshExtensionsWithCompletion:^{
      DewEngineCore* s2 = weakSelf;
      if (!s2 || [s2 extensionWithIdentifier:identifier]) {
        finish(s2 != nil, @"already installed");
        done();
        return;
      }
      double t0 = NowMs();
      [s2 suppressPostInstallTabsFor:60];
      [s2 installFromWebStore:identifier
                     manifest:manifestCopy
                  intoProfile:DewProfileKindShared
                    profileID:nil
                   completion:^(DewProfileInstallStatus status, NSString* error) {
                     const BOOL got = status == DewProfileInstallInstalled || status == DewProfileInstallAlreadyInstalled;
                     NSString* result = StoreResult(status, error);
                     [weakSelf storeAnsweredQuietInstall:identifier mayInstall:got];
                     // Dew's list (read from the management page) catches up with Chrome's.
                     [weakSelf waitShared:identifier
                                 deadline:NowMs() + (got ? 10000 : 0)
                               completion:^(BOOL installed) {
                                 DewEngineCore* s3 = weakSelf;
                                 Log("extensions: install of %s into the shared profile (a private page's, or an import's): %s "
                                     "(%s, %.0f ms)", identifier.UTF8String, installed ? "installed" : "NOT installed",
                                     result.UTF8String, NowMs() - t0);
                                 [s3.delegate engineExtensionsDidChange:s3];
                                 finish(installed, result);
                                 done();
                               }];
                   }];
    }];
  });
}

- (void)installWebStoreExtension:(NSString*)identifier
                        manifest:(NSString*)manifest
                            name:(NSString*)name
                      completion:(void (^)(BOOL installed, NSString* result))completion {
  // An import: the welcome / help tabs the extension opens on its own as it installs are closed unseen.
  [self beginQuietTabsForExtensionInstall:identifier];
  __weak DewEngineCore* weakSelf = self;
  NSString* identifierCopy = [identifier copy];
  void (^finish)(BOOL, NSString*) = [completion copy];
  [self installWebStoreExtensionInSharedProfile:identifier
                                       manifest:manifest
                                           name:name
                                     completion:^(BOOL installed, NSString* result) {
                                       [weakSelf endQuietTabsForExtensionInstall:identifierCopy installed:installed];
                                       finish(installed, result);
                                     }];
}

/// Polls the shared profile's list until `identifier` is installed (or the deadline passes).
- (void)waitShared:(NSString*)identifier deadline:(double)deadlineMs completion:(void (^)(BOOL installed))completion {
  __weak DewEngineCore* weakSelf = self;
  [self refreshExtensionsWithCompletion:^{
    DewEngineCore* s = weakSelf;
    if (!s || [s extensionWithIdentifier:identifier] || NowMs() > deadlineMs) {
      completion(s && [s extensionWithIdentifier:identifier]);
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [weakSelf waitShared:identifier deadline:deadlineMs completion:completion];
    });
  }];
}

@end
