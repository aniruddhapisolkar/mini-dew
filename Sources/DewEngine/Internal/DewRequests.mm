// Value objects and one-shot request objects bridging CEF callbacks to the app.
#import "DewInternal.h"
#include "DewPatchExports.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>

#include <cstdlib>
#include <cstring>

#include "include/cef_x509_certificate.h"

using namespace dew;

namespace {

// Chromium patch 0007 (docs/engine-cef-patches): a handled download's Safe Browsing verdict and "keep" for a flagged
// one. CEF has neither; Chrome holds a flagged file until it's kept or deleted. A download is identified by its GUID
// (its id is only unique per profile, and only the page that started it can resolve that).
struct DownloadDangerExports {
  bool (*guid)(int browserID, uint32_t downloadID, char* out, size_t outSize) = nullptr;
  int (*dangerType)(const char* guid) = nullptr;  // download::DownloadDangerType, 0, -1 unknown
  bool (*keep)(const char* guid) = nullptr;
  // {state (IN_PROGRESS, COMPLETE, CANCELED, INTERRUPTED), paused, received, total, danger type, interrupt reason}
  bool (*info)(const char* guid, int64_t out[6]) = nullptr;
};

// The loaded CEF framework's image, for the Dew patches' exports (nil if it isn't loaded).
void* FrameworkHandle() {
  static void* const handle = [] () -> void* {
    // CefScopedLibraryLoader loaded the framework (RTLD_LOCAL): reopen that image under the name dyld knows it by.
    for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
      const char* name = _dyld_get_image_name(i);
      if (name && strstr(name, "/Chromium Embedded Framework.framework/")) {
        return dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD);
      }
    }
    return nullptr;
  }();
  return handle;
}

const DownloadDangerExports& DangerExports() {
  static const DownloadDangerExports exports = [] {
    DownloadDangerExports e;
    if (void* handle = FrameworkHandle()) {
      e.guid = (bool (*)(int, uint32_t, char*, size_t))dew::EngineExport(handle, "download_guid");
      e.dangerType = (int (*)(const char*))dew::EngineExport(handle, "download_danger_type");
      e.keep = (bool (*)(const char*))dew::EngineExport(handle, "download_keep_dangerous");
      e.info = (bool (*)(const char*, int64_t*))dew::EngineExport(handle, "download_info");
    }
    return e;
  }();
  return exports;
}

}  // namespace

namespace dew {
void* FrameworkImage() {
  return FrameworkHandle();
}

void* EngineExport(void* image, const char* name) {
  return PatchExport(image, name);
}

void* EngineExport(const char* name) {
  return PatchExport(FrameworkHandle(), name);
}

bool DownloadDangerSupported() {
  return DangerExports().guid && DangerExports().dangerType && DangerExports().keep && DangerExports().info;
}

bool OffTheRecordOfProfileSupported() {
  static const bool supported = [] {
    void* handle = FrameworkHandle();
    auto fn = handle ? (bool (*)())dew::EngineExport(handle, "off_the_record_of_profile_supported") : nullptr;
    return fn && fn();
  }();
  return supported;
}

bool MainFrameFullRateExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "main_frame_full_rate_v1") != nullptr;
  }();
  return exported;
}

bool HiddenGpuEvictExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "hidden_gpu_evict_v1") != nullptr;
  }();
  return exported;
}

bool ParkHiddenCompositorExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "park_hidden_compositor_v1") != nullptr;
  }();
  return exported;
}

void ReclaimBrowserMemoryIfSupported() {
  using ReclaimFn = void (*)(void);
  static const ReclaimFn fn = []() -> ReclaimFn {
    void* handle = FrameworkHandle();
    return handle ? reinterpret_cast<ReclaimFn>(dew::EngineExport(handle, "reclaim_browser_memory_v1")) : nullptr;
  }();
  if (fn) {
    fn();
  }
}

static bool g_devToolsDock = false;

bool EnableDevToolsDock() {
  using DockFn = int (*)(int);
  void* handle = FrameworkHandle();
  auto fn = handle ? reinterpret_cast<DockFn>(dew::EngineExport(handle, "devtools_dock_v1")) : nullptr;
  g_devToolsDock = fn && !getenv("DEW_ENGINE_NO_DEVTOOLS_DOCK") && fn(1) == 1;
  return g_devToolsDock;
}

bool DevToolsDockEnabled() {
  return g_devToolsDock;
}

bool DevToolsDockedKeysSupported() {
  static const bool supported = [] {
    void* handle = FrameworkHandle();
    auto fn = handle ? (int (*)())dew::EngineExport(handle, "devtools_docked_keys_v1") : nullptr;
    return fn && fn() == 1;
  }();
  return supported;
}

using DevToolsOwnWindowFn = int (*)(int, int);

static DevToolsOwnWindowFn DevToolsOwnWindowExport() {
  static const DevToolsOwnWindowFn fn = [] {
    void* handle = FrameworkHandle();
    return handle ? reinterpret_cast<DevToolsOwnWindowFn>(dew::EngineExport(handle, "devtools_own_window_v1")) : nullptr;
  }();
  return fn;
}

bool DevToolsOwnWindowSupported() {
  return DevToolsOwnWindowExport() != nullptr;
}

bool SetDevToolsOwnWindow(int browserId, bool ownWindow) {
  DevToolsOwnWindowFn fn = DevToolsOwnWindowExport();
  return fn && browserId > 0 && fn(browserId, ownWindow ? 1 : 0) == 1;
}

namespace {

using BeforeUnloadDoneFn = void (*)(void* context, int browserId, bool leave);

struct BeforeUnloadExports {
  int (*has)(int) = nullptr;
  bool (*ask)(int, void*, BeforeUnloadDoneFn) = nullptr;
};

const BeforeUnloadExports& BeforeUnload() {
  static const BeforeUnloadExports exports = [] {
    BeforeUnloadExports e;
    void* handle = FrameworkHandle();
    if (!handle) {
      return e;
    }
    e.has = (int (*)(int))dew::EngineExport(handle, "page_has_before_unload_v1");
    e.ask = (bool (*)(int, void*, BeforeUnloadDoneFn))dew::EngineExport(handle, "page_ask_before_unload_v1");
    if (!e.has || !e.ask) {
      e = BeforeUnloadExports();
    }
    return e;
  }();
  return exports;
}

// The engine's answer (UI thread, which is the main thread): the block the ask kept.
void BeforeUnloadAnswered(void* context, int, bool leave) {
  void (^done)(BOOL) = (__bridge_transfer void (^)(BOOL))context;
  done(leave);
}

}  // namespace

int PageHasBeforeUnload(int browserId) {
  const BeforeUnloadExports& e = BeforeUnload();
  return e.has && browserId > 0 ? e.has(browserId) : -1;
}

bool AskBeforeUnload(int browserId, void (^done)(BOOL leave)) {
  const BeforeUnloadExports& e = BeforeUnload();
  if (!e.ask || browserId <= 0 || !done) {
    return false;
  }
  void* context = (__bridge_retained void*)[done copy];
  if (e.ask(browserId, context, BeforeUnloadAnswered)) {
    return true;
  }
  (void)(__bridge_transfer id)context;  // not asked: nothing will answer
  return false;
}

bool AutoplaySitePolicyExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "autoplay_site_policy_v1") != nullptr;
  }();
  return exported;
}

bool BlockHiddenAutoplayExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "block_hidden_autoplay_v1") != nullptr;
  }();
  return exported;
}

using PumpScheduleUsSetterFn = int (*)(void (*)(int64_t));

static PumpScheduleUsSetterFn PumpScheduleUsSetter() {
  static const PumpScheduleUsSetterFn fn = []() -> PumpScheduleUsSetterFn {
    void* handle = FrameworkHandle();
    return handle ? reinterpret_cast<PumpScheduleUsSetterFn>(
        dew::EngineExport(handle, "set_pump_schedule_us_v1")) : nullptr;
  }();
  return fn;
}

bool PumpScheduleUsExported() {
  return PumpScheduleUsSetter() != nullptr;
}

bool InstallPumpScheduleUs(void (*_Nullable fn)(int64_t delay_us)) {
  PumpScheduleUsSetterFn setter = PumpScheduleUsSetter();
  return setter && setter(fn) == 1;
}

bool NativeMediaHookExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "capture_media_hook_v1") != nullptr;
  }();
  return exported;
}

using ReleaseGlobalRequestContextFn = bool (*)();

static ReleaseGlobalRequestContextFn ReleaseGlobalRequestContextSymbol() {
  static const ReleaseGlobalRequestContextFn fn = []() -> ReleaseGlobalRequestContextFn {
    void* handle = FrameworkHandle();
    return handle ? reinterpret_cast<ReleaseGlobalRequestContextFn>(
                        dew::EngineExport(handle, "release_global_request_context_v1"))
                  : nullptr;
  }();
  return fn;
}

bool ChromeMadeBrowsersAfterGlobalReleaseSupported() {
  static const bool supported = [] {
    void* handle = FrameworkHandle();
    auto fn = handle ? (int (*)())dew::EngineExport(handle, "chrome_made_browsers_after_global_release_v1") : nullptr;
    return fn && fn() == 1;
  }();
  return supported;
}

// Chromium patch 0055 (FedCM in an embedder's windows): FedCM's dialogs fall back to the bubble, and
// its IdP pop-up can be told apart. Without it FedCM stays off (DewEngineCore.mm).
bool FedCmInEmbedderSupported() {
  static const bool supported = [] {
    void* handle = FrameworkHandle();
    auto fn = handle ? (int (*)())dew::EngineExport(handle, "fedcm_in_embedder_v1") : nullptr;
    return fn && fn() == 1;
  }();
  return supported;
}

bool FedCmEnabled() {
  return FedCmInEmbedderSupported() && !getenv("DEW_ENGINE_NO_FEDCM");
}

// Patch 0055: whether FedCM is opening its IdP pop-up right now (inside FedCmModalDialogView::ShowPopupWindow's
// OpenURLFromTab, which calls CefRequestHandler::OnOpenURLFromTab on the UI thread). False without the patch.
bool FedCmPopupOpening() {
  static int (*const fn)() = [] {
    void* handle = FrameworkHandle();
    return handle ? (int (*)())dew::EngineExport(handle, "fedcm_popup_opening_v1") : nullptr;
  }();
  return fn && fn() != 0;
}

// Chromium patch 0059 (after 0055): FedCM's bubble shows whole in a page narrower than it (a side pane, a small
// window), overhanging the page's edge if need be, instead of hiding and leaving the sign-in waiting.
bool FedCmNarrowPagesSupported() {
  static const bool supported = [] {
    void* handle = FrameworkHandle();
    auto fn = handle ? (int (*)())dew::EngineExport(handle, "fedcm_narrow_pages_v1") : nullptr;
    return fn && fn() == 1;
  }();
  return supported;
}

namespace {

struct FedCmRoomExports {
  void (*setHandler)(int (*)(int browserID, int width)) = nullptr;
  void (*withdrawn)(int browserID, int forGood) = nullptr;
};

const FedCmRoomExports& FedCmRoom() {
  static const FedCmRoomExports exports = [] {
    FedCmRoomExports e;
    void* handle = FrameworkHandle();
    if (handle) {
      e.setHandler = (void (*)(int (*)(int, int)))dew::EngineExport(handle, "fedcm_set_room_handler_v1");
      e.withdrawn = (void (*)(int, int))dew::EngineExport(handle, "fedcm_room_withdrawn_v1");
    }
    if (!e.setHandler || !e.withdrawn) {
      e = FedCmRoomExports();
    }
    return e;
  }();
  return exports;
}

// Chromium's UI thread (the main thread). The app answers at once and only records the need: it must not call back into
// the engine while Chromium is laying the chooser out.
int OnFedCmRoom(int browserID, int width) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  id<DewBrowserDelegate> delegate = browser.delegate;
  if (!browser || ![delegate respondsToSelector:@selector(browser:fedcmChooserWantsWidth:)]) {
    return 0;
  }
  return [delegate browser:browser fedcmChooserWantsWidth:(CGFloat)width] ? 1 : 0;
}

}  // namespace

void InstallFedCmRoomHandler() {
  if (FedCmRoom().setHandler) {
    FedCmRoom().setHandler(&OnFedCmRoom);
  }
}

void FedCmRoomWithdrawn(int cefIdentifier, bool forGood) {
  if (FedCmRoom().withdrawn && cefIdentifier) {
    FedCmRoom().withdrawn(cefIdentifier, forGood ? 1 : 0);
  }
}

bool ReleaseGlobalRequestContextSupported() {
  return ReleaseGlobalRequestContextSymbol() != nullptr;
}

bool ReleaseGlobalRequestContext() {
  auto fn = ReleaseGlobalRequestContextSymbol();
  return fn && fn();
}

bool NativePasskeyGateExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "native_passkey_gate_v1") != nullptr;
  }();
  return exported;
}

using CopySurfaceRegionFn = bool (*)(int, int, int, int, int, int, int, int, void*, SurfaceCopyCallback);

static CopySurfaceRegionFn CopySurfaceRegionSymbol() {
  static const CopySurfaceRegionFn fn = []() -> CopySurfaceRegionFn {
    void* handle = FrameworkHandle();
    return handle ? reinterpret_cast<CopySurfaceRegionFn>(dew::EngineExport(handle, "copy_surface_region_v1")) : nullptr;
  }();
  return fn;
}

bool CopySurfaceRegionSupported() {
  return CopySurfaceRegionSymbol() != nullptr;
}

bool CopySurfaceRegion(int browserID,
                       int srcX,
                       int srcY,
                       int srcW,
                       int srcH,
                       int outW,
                       int outH,
                       int timeoutMs,
                       void* ctx,
                       SurfaceCopyCallback callback) {
  auto fn = CopySurfaceRegionSymbol();
  if (!fn) {
    return false;
  }
  return fn(browserID, srcX, srcY, srcW, srcH, outW, outH, timeoutMs, ctx, callback);
}

// Chromium patch 0033: Chrome's "Allow this time" (dew::AllowOnceSupported).
struct AllowOnceExports {
  int (*prompt)(uint64_t promptID) = nullptr;
  int (*mediaGrant)(int browserID, const char* siteURL, uint32_t kinds) = nullptr;
  int (*mediaGranted)(int browserID, const char* siteURL) = nullptr;
};

static const AllowOnceExports& AllowOnce() {
  static const AllowOnceExports exports = [] {
    AllowOnceExports e;
    if (void* handle = FrameworkHandle()) {
      e.prompt = (int (*)(uint64_t))dew::EngineExport(handle, "permission_prompt_allow_once_v1");
      e.mediaGrant = (int (*)(int, const char*, uint32_t))dew::EngineExport(handle, "media_allow_once_v1");
      e.mediaGranted = (int (*)(int, const char*))dew::EngineExport(handle, "media_allowed_once_v1");
    }
    if (!e.prompt || !e.mediaGrant || !e.mediaGranted) {
      e = AllowOnceExports();
    }
    return e;
  }();
  return exports;
}

static uint32_t CefMediaPermissions(DewMediaKinds kinds) {
  return ((kinds & DewMediaMicrophone) ? CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE : 0) |
         ((kinds & DewMediaCamera) ? CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE : 0);
}

static DewMediaKinds MediaKindsFromCef(int permissions) {
  if (permissions <= 0) {
    return 0;
  }
  return ((permissions & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) ? DewMediaMicrophone : 0) |
         ((permissions & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) ? DewMediaCamera : 0);
}

bool AllowOnceSupported() {
  return AllowOnce().prompt != nullptr;
}

bool ArmPromptAllowOnce(uint64_t promptId) {
  return AllowOnce().prompt && AllowOnce().prompt(promptId) == 1;
}

DewMediaKinds MediaAllowOnce(CefRefPtr<CefBrowser> browser, const std::string& siteURL, DewMediaKinds kinds) {
  uint32_t permissions = CefMediaPermissions(kinds);
  if (!AllowOnce().mediaGrant || !browser || siteURL.empty() || !permissions) {
    return 0;
  }
  return MediaKindsFromCef(AllowOnce().mediaGrant(browser->GetIdentifier(), siteURL.c_str(), permissions));
}

DewMediaKinds MediaAllowedOnce(CefRefPtr<CefBrowser> browser, const std::string& siteURL) {
  if (!AllowOnce().mediaGranted || !browser || siteURL.empty()) {
    return 0;
  }
  return MediaKindsFromCef(AllowOnce().mediaGranted(browser->GetIdentifier(), siteURL.c_str()));
}

bool NativeFormSignalExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "native_form_signal_v1") != nullptr;
  }();
  return exported;
}

bool NativeFormSignalV2Exported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "native_form_signal_v2") != nullptr;
  }();
  return exported;
}

bool NativeFormSignalV3Exported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "native_form_signal_v3") != nullptr;
  }();
  return exported;
}

bool NativeFormSignalV4Exported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "native_form_signal_v4") != nullptr;
  }();
  return exported;
}

bool NativePrintHoldExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle &&
           dew::EngineExport(handle, "native_print_hold_v1") != nullptr &&
           dew::EngineExport(handle, "set_frame_shown_v1") != nullptr &&
           dew::EngineExport(handle, "set_frame_native_hooks_v1") != nullptr;
  }();
  return exported;
}

bool NativeSubframeBootstrapExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle &&
           dew::EngineExport(handle, "native_passkey_gate_v1") != nullptr &&
           dew::EngineExport(handle, "set_form_wake_callback_v1") != nullptr &&
           dew::EngineExport(handle, "blink_focused_control_is_candidate_v1") != nullptr &&
           dew::EngineExport(handle, "native_broken_link_repair_v1") != nullptr &&
           dew::EngineExport(handle, "set_trusted_input_callback_v1") != nullptr &&
           dew::EngineExport(handle, "set_form_submit_callback_v1") != nullptr &&
           dew::EngineExport(handle, "frame_had_recent_trusted_input_v1") != nullptr &&
           dew::EngineExport(handle, "native_print_hold_v1") != nullptr &&
           dew::EngineExport(handle, "set_frame_shown_v1") != nullptr &&
           dew::EngineExport(handle, "set_frame_native_hooks_v1") != nullptr &&
           dew::EngineExport(handle, "register_media_wake_v1") != nullptr &&
           dew::EngineExport(handle, "capture_media_hooks_v2") != nullptr;
  }();
  return exported;
}

bool NativeFormResetExported() {
  static const bool exported = [] {
    void* handle = FrameworkHandle();
    return handle && dew::EngineExport(handle, "set_form_reset_callback_v1") != nullptr;
  }();
  return exported;
}

const char* NativeFormSignalFilter() {
  const char* v = getenv("DEW_ENGINE_FORM_SIGNAL");
  if (v && strcmp(v, "v1") == 0) {
    return "v1";
  }
  if (NativeFormSignalV4Exported()) {
    return "v4";
  }
  if (v && strcmp(v, "v2") == 0) {
    return NativeFormSignalV2Exported() ? "v2" : "v1";
  }
  if (NativeFormSignalV3Exported()) {
    return "v3";
  }
  return NativeFormSignalV2Exported() ? "v2" : "v1";
}

NSString* const kOffTheRecordFolderPrefix = @"OffTheRecord-";

bool IsOffTheRecordCachePath(const CefString& path) {
  if (path.empty()) {
    return true;
  }
  return [ToNS(path).lastPathComponent hasPrefix:kOffTheRecordFolderPrefix];
}

NSString* _Nullable OffTheRecordParentID(NSString* _Nullable profileID) {
  NSRange slash = [profileID rangeOfString:@"/"];
  return slash.location == NSNotFound || slash.location == 0 ? nil : [profileID substringToIndex:slash.location];
}

const PageDiscardExports& PageDiscard() {
  static const PageDiscardExports exports = [] {
    PageDiscardExports e;
    void* handle = FrameworkHandle();
    if (!handle) {
      return e;
    }
    e.supported = (bool (*)())dew::EngineExport(handle, "page_discard_supported");
    e.discard = (int (*)(int))dew::EngineExport(handle, "page_discard");
    e.wasDiscarded = (int (*)(int))dew::EngineExport(handle, "page_was_discarded");
    e.loadIfNecessary = (bool (*)(int))dew::EngineExport(handle, "page_load_if_necessary");
    if (!e.supported || !e.discard || !e.wasDiscarded || !e.loadIfNecessary) {
      e = PageDiscardExports();
    }
    return e;
  }();
  return exports;
}

const PopupsInPageExports& PopupsInPage() {
  static const PopupsInPageExports exports = [] {
    PopupsInPageExports e;
    void* handle = FrameworkHandle();
    if (!handle) {
      return e;
    }
    e.hold = (int (*)(int))dew::EngineExport(handle, "popups_in_page_hold");
    e.release = (void (*)(int))dew::EngineExport(handle, "popups_in_page_release");
    if (!e.hold || !e.release) {
      e = PopupsInPageExports();
    }
    return e;
  }();
  return exports;
}

static NSString* g_extensionPriorityMode = @"";
NSString* ExtensionPriorityMode() {
  return g_extensionPriorityMode;
}
void SetExtensionPriorityMode(NSString* mode) {
  g_extensionPriorityMode = [mode copy];
}

const ExtensionLeaseExports& ExtensionLease() {
  static const ExtensionLeaseExports exports = [] {
    ExtensionLeaseExports e;
    void* handle = FrameworkHandle();
    if (!handle) {
      return e;
    }
    e.lease = (int (*)(int))dew::EngineExport(handle, "extension_lease_v1");
    e.state = (bool (*)(int*, int*))dew::EngineExport(handle, "extension_lease_state_v1");
    if (!e.lease || !e.state) {
      e = ExtensionLeaseExports();
    }
    return e;
  }();
  return exports;
}

const PageContentExports& PageContent() {
  static const PageContentExports exports = [] {
    PageContentExports e;
    if (void* handle = FrameworkHandle()) {
      e.get = (decltype(e.get))dew::EngineExport(handle, "page_content");
    }
    return e;
  }();
  return exports;
}

const ExtensionClickExports& ExtensionClickPatch() {
  static const ExtensionClickExports exports = [] {
    ExtensionClickExports e;
    void* handle = FrameworkHandle();
    if (!handle) {
      return e;
    }
    e.setPopupHandler = (void (*)(bool (*)(int, int, const char*, const char*)))
        dew::EngineExport(handle, "extension_action_set_popup_handler");
    e.popupShown = (bool (*)(int, bool))dew::EngineExport(handle, "extension_action_popup_shown");
    e.run = (int (*)(int, const char*))dew::EngineExport(handle, "extension_action_run");
    e.popupURL = (bool (*)(int, const char*, char*, size_t))dew::EngineExport(handle, "extension_action_popup_url");
    if (!e.setPopupHandler || !e.popupShown || !e.run || !e.popupURL) {
      e = ExtensionClickExports();
    }
    return e;
  }();
  return exports;
}

const ExtensionActionExports& ExtensionAction() {
  static const ExtensionActionExports exports = [] {
    ExtensionActionExports e;
    void* handle = FrameworkHandle();
    if (!handle) {
      return e;
    }
    e.setCallback = (decltype(e.setCallback))dew::EngineExport(handle, "extension_action_set_callback");
    e.watch = (decltype(e.watch))dew::EngineExport(handle, "extension_action_watch");
    e.state = (decltype(e.state))dew::EngineExport(handle, "extension_action_state");
    if (!e.setCallback || !e.watch || !e.state) {
      e = ExtensionActionExports();
    }
    return e;
  }();
  return exports;
}
}  // namespace dew

@implementation DewPopupFeatures
@end

@implementation DewContextMenuContext
@end

@implementation DewContextMenuAction
- (instancetype)initWithIdentifier:(NSString*)identifier title:(NSString*)title {
  if ((self = [super init])) {
    _identifier = [identifier copy];
    _title = [title copy];
  }
  return self;
}
@end

@implementation DewNavigationEntry
@end

@implementation DewUserScript
- (instancetype)init {
  if ((self = [super init])) {
    _name = @"";
    _source = @"";
    _matches = @[];
  }
  return self;
}
@end

@implementation DewCookie
- (instancetype)init {
  if ((self = [super init])) {
    _name = @"";
    _value = @"";
    _domain = @"";
    _path = @"/";
  }
  return self;
}
@end

@implementation DewExtensionInfo
- (instancetype)init {
  if ((self = [super init])) {
    _permissions = @[];
    _addedPermissions = @[];
    _apiPermissions = @[];
    _hostPermissions = @[];
  }
  return self;
}
@end

@implementation DewExtensionSidePanel
@end

@implementation DewExtensionActionState
@end

// MARK: - Permission prompts (geolocation, notifications, clipboard, ...)

namespace {
// A block run as a CEF task (`CefPostTask`).
class DewPermissionBlockTask final : public CefTask {
 public:
  explicit DewPermissionBlockTask(void (^run)(void)) : run_([run copy]) {}
  void Execute() override { run_(); }

 private:
  void (^run_)(void);
  IMPLEMENT_REFCOUNTING(DewPermissionBlockTask);
};
}  // namespace

@implementation DewPermissionRequest {
  CefRefPtr<CefMediaAccessCallback> _media;
  uint32_t _requested;
  CefRefPtr<CefPermissionPromptCallback> _prompt;
  CefRefPtr<CefRequestContext> _context;
  // Chrome closed the prompt (the page navigated or closed): `dismissFromEngine` from `onDismissPermissionPrompt`.
  BOOL _engineClosed;
}

- (instancetype)initMediaWithOrigin:(NSURL*)origin
                              kinds:(DewPermissionKinds)kinds
                          requested:(uint32_t)requested
                           callback:(CefRefPtr<CefMediaAccessCallback>)callback {
  if ((self = [super init])) {
    _origin = origin;
    _kinds = kinds;
    _requested = requested;
    _media = callback;
    _isMediaRequest = YES;
  }
  return self;
}

- (instancetype)initPromptWithOrigin:(NSURL*)origin
                               kinds:(DewPermissionKinds)kinds
                            promptId:(uint64_t)promptId
                             context:(CefRefPtr<CefRequestContext>)context
                            callback:(CefRefPtr<CefPermissionPromptCallback>)callback {
  if ((self = [super init])) {
    _origin = origin;
    _kinds = kinds;
    _promptId = promptId;
    _context = context;
    _prompt = callback;
  }
  return self;
}

// The kinds Chrome can grant this time only that Dew's prompt asks about (its temporary grants; patch 0033 checks again).
static const DewPermissionKinds kAllowOnceKinds = DewPermissionGeolocation | DewPermissionCamera | DewPermissionMicrophone;

- (BOOL)canAllowOnce {
  return _prompt && _kinds != 0 && (_kinds & ~kAllowOnceKinds) == 0 && AllowOnceSupported();
}

- (void)respondWithDecision:(DewPermissionDecision)decision remember:(BOOL)remember {
  if (_hasResponded) {
    return;
  }
  _hasResponded = YES;
  if (_media) {
    _media->Continue(decision == DewPermissionDecisionAllow ? _requested : 0);
    _media = nullptr;
  }
  if (_prompt) {
    // Chrome keeps ACCEPT and DENY for the site (ALLOW / BLOCK in its content settings); DISMISS keeps nothing, so a
    // Don't allow without "Remember for this site" asks again next time.
    cef_permission_request_result_t r = decision == DewPermissionDecisionAllow                ? CEF_PERMISSION_RESULT_ACCEPT
                                        : decision == DewPermissionDecisionDeny && remember ? CEF_PERMISSION_RESULT_DENY
                                                                                             : CEF_PERMISSION_RESULT_DISMISS;
    // An Allow without "Remember for this site": this time only (Chrome's in-memory grant, ended by Chrome).
    // If the engine won't (the prompt went, or holds a kind Chrome can't grant once), nothing is kept: an Allow the
    // person didn't ask to keep must never be saved. Kinds it can't grant once ask "Always allow" (`canAllowOnce`).
    if (r == CEF_PERMISSION_RESULT_ACCEPT && !remember && self.canAllowOnce && !ArmPromptAllowOnce(_promptId)) {
      Log("permission prompt %llu: allow once refused by the engine; dismissed", (unsigned long long)_promptId);
      r = CEF_PERMISSION_RESULT_DISMISS;
    }
    _prompt->Continue(r);
    _prompt = nullptr;
  }
}

- (void)dismissFromEngine {
  _engineClosed = YES;
  if (_hasResponded) {
    return;
  }
  _hasResponded = YES;
  if (_media) {
    _media->Cancel();
    _media = nullptr;
  }
  if (_prompt) {
    _prompt->Continue(CEF_PERMISSION_RESULT_DISMISS);
    _prompt = nullptr;
  }
  void (^closed)(void) = _onEngineClose;
  _onEngineClose = nil;
  if (closed) {
    dispatch_async(dispatch_get_main_queue(), closed);
  }
}

// Chrome counts every dismissed ask per site and kind in PERMISSION_AUTOBLOCKER_DATA (keyed by the asking origin alone)
// and blocks the site's asks of that kind for 7 days once a kind's count reaches 3, counts left over from an ended block
// included (`PermissionRequestManager::RecordActionAndGetEmbargoStatus` → `PermissionDecisionAutoBlocker::
// RecordDismissAndEmbargo`, which reads the record, adds one and writes it back as the dismissal is handled; an Ignore
// counts too, 4 to a block). Dew's own no to a page nobody sees is no dismissal of the person's. It runs in a UI task of
// its own, after OnShowPermissionPrompt has returned and CEF has attached the callback, so `Continue` has Chrome count at
// once, inside the task: the site's record is read, every kind's count in it set to 0 (Chrome's +1 never reaches a
// block, so nothing is blocked or announced to the page), the ask dismissed, and the record put back as it was, with
// nothing else running in between (`GetWebsiteSetting`/`SetWebsiteSetting` act at once on the UI thread). A private
// profile reads the regular one's record until it has its own (inherited in incognito): putting it back keeps that copy
// for the private session, which then doesn't see later changes from regular windows.
static CefRefPtr<CefValue> ZeroedDismissCounts(CefRefPtr<CefValue> record) {
  if (!record || record->GetType() != VTYPE_DICTIONARY) {
    return nullptr;
  }
  CefRefPtr<CefDictionaryValue> copy = record->GetDictionary()->Copy(false);
  CefDictionaryValue::KeyList kinds;
  copy->GetKeys(kinds);
  bool zeroed = false;
  for (const CefString& kind : kinds) {
    if (copy->GetType(kind) != VTYPE_DICTIONARY) {
      continue;
    }
    CefRefPtr<CefDictionaryValue> counts = copy->GetDictionary(kind);
    if (counts->GetType("dismiss_count") == VTYPE_INT && counts->GetInt("dismiss_count") > 0) {
      counts->SetInt("dismiss_count", 0);
      zeroed = true;
    }
  }
  if (!zeroed) {
    return nullptr;
  }
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetDictionary(copy);
  return value;
}

- (void)dismissUnseen {
  if (_hasResponded) {
    return;
  }
  if (!_prompt || !_context || !_origin.absoluteString) {
    [self respondWithDecision:DewPermissionDecisionDismiss remember:NO];
    return;
  }
  _hasResponded = YES;
  CefRefPtr<CefPermissionPromptCallback> prompt = _prompt;
  _prompt = nullptr;
  CefRefPtr<CefRequestContext> context = _context;
  CefString site(_origin.absoluteString.UTF8String);
  DewPermissionRequest* request = self;
  bool posted = CefPostTask(TID_UI, new DewPermissionBlockTask(^{
    // Chrome closed it meanwhile: nothing to answer or count, and the record is left alone.
    if (request->_engineClosed) {
      return;
    }
    const cef_content_setting_types_t type = CEF_CONTENT_SETTING_TYPE_PERMISSION_AUTOBLOCKER_DATA;
    CefRefPtr<CefValue> before = context->GetWebsiteSetting(site, CefString(), type);
    CefRefPtr<CefValue> zeroed = ZeroedDismissCounts(before);
    if (zeroed) {
      context->SetWebsiteSetting(site, CefString(), type, zeroed);
    }
    prompt->Continue(CEF_PERMISSION_RESULT_DISMISS);
    // The design rests on Chrome counting inside `Continue` (CEF runs the callback at once once it's attached). If an
    // engine update ever posts it instead, the count would land after the put-back. An unchanged record also means a
    // kind or origin Chrome doesn't count, so the log only says what it saw.
    CefRefPtr<CefValue> after = context->GetWebsiteSetting(site, CefString(), type);
    CefRefPtr<CefValue> expected = zeroed ? zeroed : before;
    if ((!after && !expected) || (after && expected && after->IsEqual(expected))) {
      Log("uncounted dismiss: the site's record didn't change in the task (prompt %llu)", (unsigned long long)request.promptId);
    }
    // nullptr: the site had no record; setting none removes the one this dismissal made.
    context->SetWebsiteSetting(site, CefString(), type, before);
  }));
  if (!posted) {
    // The UI thread is going away (engine shutdown): a plain dismissal.
    prompt->Continue(CEF_PERMISSION_RESULT_DISMISS);
  }
}

- (void)dealloc {
  // Dropped unanswered: nobody shows it any more, so nobody is told.
  _onEngineClose = nil;
  [self dismissFromEngine];
}
@end

// MARK: - JS dialogs

@implementation DewUnresponsiveRequest {
  void (^_wait)(void);
  void (^_terminate)(void);
}

- (instancetype)initWithWait:(void (^)(void))wait terminate:(void (^)(void))terminate {
  if ((self = [super init])) {
    _wait = [wait copy];
    _terminate = [terminate copy];
  }
  return self;
}

// Waiting once doesn't take Reload away: the page may still be stuck later (terminate works until the page answers).
- (void)keepWaiting {
  void (^wait)(void) = _wait;
  _wait = nil;
  if (wait) {
    wait();
  }
}

- (void)terminate {
  void (^terminate)(void) = _terminate;
  _wait = nil;
  _terminate = nil;
  if (terminate) {
    terminate();
  }
}

@end

@implementation DewJSDialogRequest {
  CefRefPtr<CefJSDialogCallback> _callback;
}

- (instancetype)initWithKind:(DewJSDialogKind)kind
                      origin:(NSURL*)origin
                     message:(NSString*)message
               defaultPrompt:(NSString*)defaultPrompt
                    isReload:(BOOL)isReload
                    callback:(CefRefPtr<CefJSDialogCallback>)callback {
  if ((self = [super init])) {
    _kind = kind;
    _origin = origin;
    _message = [message copy] ?: @"";
    _defaultPrompt = [defaultPrompt copy] ?: @"";
    _isReload = isReload;
    _callback = callback;
  }
  return self;
}

- (void)respondAccept:(BOOL)accept text:(NSString*)text {
  if (_hasResponded || !_callback) {
    return;
  }
  _hasResponded = YES;
  _callback->Continue(accept, ToStd(text ?: @""));
  _callback = nullptr;
}

- (void)cancelFromEngine {
  _hasResponded = YES;
  _callback = nullptr;
}

// The engine ended the dialog (CEF's OnResetDialogState, the page closed). It's answered "cancel" on the next turn, not
// inside CEF's call (which can come while the page is being destroyed), and whoever shows it takes it down.
- (void)dismissFromEngine {
  if (_hasResponded || !_callback) {
    return;
  }
  _hasResponded = YES;
  CefRefPtr<CefJSDialogCallback> callback = _callback;
  _callback = nullptr;
  void (^cancelled)(void) = _onEngineCancel;
  _onEngineCancel = nil;
  dispatch_async(dispatch_get_main_queue(), ^{
    callback->Continue(false, CefString());
    if (cancelled) {
      cancelled();
    }
  });
}

- (void)dealloc {
  if (!_hasResponded && _callback) {
    // Dropped without an answer: behave like "Cancel" (beforeunload: stay on page).
    _callback->Continue(false, CefString());
  }
}
@end

// MARK: - Prompts (auth, certificates, file chooser, external protocol, media capture)

@implementation DewPromptRequest {
  CefRefPtr<CefAuthCallback> _auth;
  CefRefPtr<CefCallback> _certificate;
  CefRefPtr<CefSelectClientCertificateCallback> _clientCert;
  std::vector<CefRefPtr<CefX509Certificate>> _certs;
  CefRefPtr<CefFileDialogCallback> _file;
  CefRefPtr<CefMediaAccessCallback> _media;
  uint32_t _mediaRequested;
  std::string _mediaSiteURL;
  BOOL _mediaAnswered;
  NSUInteger _mediaRevision;  // of the site's camera / microphone settings when the person answered
  __weak DewBrowser* _mediaBrowser;  // not its request context: a pending answer must not keep a private page's alive
  void (^_externalOpen)(BOOL open, BOOL remember);
  void (^_mediaGranted)(DewMediaKinds kinds);
  uint64_t _displayRequest;  // patch 0053
}

- (instancetype)initWithKind:(DewPromptKind)kind {
  if ((self = [super init])) {
    _kind = kind;
    _realm = @"";
    _errorDescription = @"";
    _host = @"";
    _certificateSubjects = @[];
    _title = @"";
    _defaultPath = @"";
    _acceptTypes = @[];
  }
  return self;
}

+ (instancetype)httpAuthWithOrigin:(NSURL*)origin
                             realm:(NSString*)realm
                           isProxy:(BOOL)isProxy
                          callback:(CefRefPtr<CefAuthCallback>)callback {
  DewPromptRequest* r = [[DewPromptRequest alloc] initWithKind:DewPromptKindHTTPAuth];
  r->_origin = origin;
  r->_url = origin;
  r->_realm = [realm copy] ?: @"";
  r->_forProxy = isProxy;
  r->_auth = callback;
  return r;
}

+ (instancetype)certificateErrorWithURL:(NSURL*)url
                                   code:(NSInteger)code
                            description:(NSString*)description
                                 strict:(BOOL)strict
                      serverCertificate:(NSData*)serverCertificate
                               callback:(CefRefPtr<CefCallback>)callback {
  DewPromptRequest* r = [[DewPromptRequest alloc] initWithKind:DewPromptKindCertificateError];
  r->_url = url;
  r->_errorCode = code;
  r->_errorDescription = [description copy] ?: @"";
  r->_strict = strict;
  r->_serverCertificate = [serverCertificate copy];
  r->_certificate = callback;
  return r;
}

+ (instancetype)clientCertificateForHost:(NSString*)host
                                 isProxy:(BOOL)isProxy
                            certificates:(const std::vector<CefRefPtr<CefX509Certificate>>&)certs
                                callback:(CefRefPtr<CefSelectClientCertificateCallback>)callback {
  DewPromptRequest* r = [[DewPromptRequest alloc] initWithKind:DewPromptKindClientCertificate];
  r->_host = [host copy] ?: @"";
  r->_forProxy = isProxy;
  NSMutableArray* subjects = [NSMutableArray array];
  for (const auto& c : certs) {
    CefRefPtr<CefX509CertPrincipal> subject = c->GetSubject();
    [subjects addObject:subject ? ToNS(subject->GetDisplayName()) : @""];
  }
  r->_certificateSubjects = subjects;
  r->_certs = certs;
  r->_clientCert = callback;
  return r;
}

+ (instancetype)fileChooserWithMode:(DewFileChooserMode)mode
                              title:(NSString*)title
                        defaultPath:(NSString*)defaultPath
                        acceptTypes:(NSArray<NSString*>*)types
                           callback:(CefRefPtr<CefFileDialogCallback>)callback {
  DewPromptRequest* r = [[DewPromptRequest alloc] initWithKind:DewPromptKindFileChooser];
  r->_fileMode = mode;
  r->_title = [title copy] ?: @"";
  r->_defaultPath = [defaultPath copy] ?: @"";
  r->_acceptTypes = [types copy] ?: @[];
  r->_file = callback;
  return r;
}

+ (instancetype)externalProtocolWithURL:(NSURL*)url
                                 origin:(NSURL*)origin
                            userGesture:(BOOL)gesture
                                handler:(void (^)(BOOL open, BOOL remember))handler {
  DewPromptRequest* r = [[DewPromptRequest alloc] initWithKind:DewPromptKindExternalProtocol];
  r->_url = url;
  r->_origin = origin;
  r->_userGesture = gesture;
  r->_externalOpen = [handler copy];
  return r;
}

+ (instancetype)mediaCaptureWithOrigin:(NSURL*)origin
                                 kinds:(DewMediaKinds)kinds
                              askKinds:(DewMediaKinds)askKinds
                             requested:(uint32_t)requested
                               siteURL:(const std::string&)siteURL
                               blocked:(BOOL)blocked
                               browser:(DewBrowser*)browser
                              callback:(CefRefPtr<CefMediaAccessCallback>)callback
                               granted:(void (^)(DewMediaKinds))granted {
  DewPromptRequest* r = [[DewPromptRequest alloc] initWithKind:DewPromptKindMediaCapture];
  r->_origin = origin;
  r->_url = origin;
  r->_mediaKinds = kinds;
  r->_mediaAskKinds = askKinds;
  r->_mediaRequested = requested;
  r->_mediaSiteURL = siteURL;
  r->_mediaBlocked = blocked;
  r->_mediaBrowser = browser;
  r->_media = callback;
  r->_mediaGranted = [granted copy];
  return r;
}

- (BOOL)mediaPreapproved {
  return _kind == DewPromptKindMediaCapture && _mediaKinds && !_mediaAskKinds && !_mediaBlocked;
}

// Only when the site is asked something (`mediaAskKinds`): a prompt about kinds the site already has, which macOS keeps
// from the app (`askAboutTurnedOff`), keeps nothing either way, so it says "Always allow" / "Not now" as before.
- (BOOL)mediaCanAllowOnce {
  return _kind == DewPromptKindMediaCapture && !_mediaSiteURL.empty() && _mediaAskKinds != 0 &&
         (_mediaKinds & ~(DewMediaCamera | DewMediaMicrophone)) == 0 && AllowOnceSupported();
}

- (void)refreshMediaFromSettings {
  DewBrowser* browser = _mediaBrowser;
  CefRefPtr<CefBrowser> cef = browser && !browser.isClosed ? browser.cefBrowser : nullptr;
  if (_kind != DewPromptKindMediaCapture || !cef || _mediaSiteURL.empty()) {
    return;
  }
  DewEngineCore* engine = [DewEngineCore current];
  CefRefPtr<CefRequestContext> context = cef->GetHost()->GetRequestContext();
  _mediaBlocked = [engine mediaKinds:_mediaKinds setTo:DewContentSettingValueBlock siteURL:_mediaSiteURL context:context] != 0;
  _mediaAskKinds = _mediaKinds & ~[engine mediaKinds:_mediaKinds
                                               setTo:DewContentSettingValueAllow
                                             siteURL:_mediaSiteURL
                                             context:context];
}

- (NSURL*)mediaSite {
  return _mediaSiteURL.empty() ? nil : [NSURL URLWithString:ToNS(_mediaSiteURL)];
}

- (BOOL)begin {
  if (_hasResponded) {
    return NO;
  }
  _hasResponded = YES;
  return YES;
}

- (void)respondUsername:(NSString*)username password:(NSString*)password {
  if (_kind != DewPromptKindHTTPAuth || ![self begin]) {
    return;
  }
  if (username) {
    _auth->Continue(ToStd(username), ToStd(password ?: @""));
  } else {
    _auth->Cancel();
  }
  _auth = nullptr;
}

- (void)respondProceed:(BOOL)proceed {
  if (_kind != DewPromptKindCertificateError || ![self begin]) {
    return;
  }
  if (proceed && !_strict) {
    _certificate->Continue();
  } else {
    _certificate->Cancel();
  }
  _certificate = nullptr;
}

- (void)respondSelectedIndex:(NSInteger)index {
  if (_kind != DewPromptKindClientCertificate || ![self begin]) {
    return;
  }
  if (index >= 0 && (size_t)index < _certs.size()) {
    _clientCert->Select(_certs[(size_t)index]);
  } else {
    _clientCert->Select(nullptr);
  }
  _clientCert = nullptr;
}

- (void)respondFileURLs:(NSArray<NSURL*>*)urls {
  if (_kind != DewPromptKindFileChooser || ![self begin]) {
    return;
  }
  if (urls.count) {
    std::vector<CefString> paths;
    for (NSURL* u in urls) {
      paths.push_back(ToStd(u.path));
    }
    _file->Continue(paths);
  } else {
    _file->Cancel();
  }
  _file = nullptr;
}

- (void)respondOpen:(BOOL)open remember:(BOOL)remember {
  if (_kind != DewPromptKindExternalProtocol || ![self begin]) {
    return;
  }
  if (_externalOpen) {
    _externalOpen(open, remember);
  }
  _externalOpen = nil;
}

- (void)noteMediaAnswered {
  if (!_mediaAnswered) {
    _mediaAnswered = YES;
    DewBrowser* browser = _mediaBrowser;
    _mediaRevision = [[DewEngineCore current] mediaSettingRevisionForSite:_mediaSiteURL
                                                              profile:browser.profileKind
                                                            profileID:browser.profileIdentifier];
  }
}

- (void)respondMediaAllowed:(DewMediaKinds)allowed remember:(BOOL)remember {
  if (_kind != DewPromptKindMediaCapture || ![self begin]) {
    return;
  }
  // CEF requires the grant to match the request exactly for getUserMedia; a partial grant is a denial.
  BOOL all = (allowed & _mediaKinds) == _mediaKinds && _mediaKinds != 0;
  // The answer may come late (macOS asked first): a page closed or moved to another site meanwhile, or a newer decision
  // for the site (Website settings, another page's prompt) wins over it — refused, nothing recorded.
  DewBrowser* browser = _mediaBrowser;
  CefRefPtr<CefBrowser> cef = browser && !browser.isClosed ? browser.cefBrowser : nullptr;
  CefRefPtr<CefFrame> main = cef ? cef->GetMainFrame() : nullptr;
  if (!main || MediaSiteURL(ToURL(main->GetURL())) != _mediaSiteURL) {
    all = NO;
  } else if (!_mediaSiteURL.empty()) {
    DewEngineCore* engine = [DewEngineCore current];
    CefRefPtr<CefRequestContext> context = cef->GetHost()->GetRequestContext();
    DewMediaKinds remembered = (_mediaKinds & (DewMediaCamera | DewMediaMicrophone)) & ~_mediaAskKinds;
    DewMediaKinds stillAllowed = [engine mediaKinds:remembered setTo:DewContentSettingValueAllow siteURL:_mediaSiteURL
                                           context:context];
    if ([engine mediaKinds:_mediaKinds setTo:DewContentSettingValueBlock siteURL:_mediaSiteURL context:context] ||
        stillAllowed != remembered ||
        (_mediaAnswered && [engine mediaSettingRevisionForSite:_mediaSiteURL
                                                       profile:browser.profileKind
                                                     profileID:browser.profileIdentifier] != _mediaRevision)) {
      all = NO;
    } else if (!self.mediaPreapproved && all && !remember && self.mediaCanAllowOnce) {
      // "Remember for this site" off: this visit only. Chrome's own one-time grant (patch 0033), so the page sees it
      // allowed as below, but in memory only, never in prefs, and ended by Chrome (the site's last page closed or gone
      // elsewhere). If the engine couldn't grant it, the request is refused: an Allow must not be kept unasked.
      DewMediaKinds asked = _mediaAskKinds & (DewMediaCamera | DewMediaMicrophone);
      DewMediaKinds granted = MediaAllowOnce(cef, _mediaSiteURL, asked);
      if (granted != asked) {
        all = NO;
      }
      bool offTheRecord = !context->IsGlobal() && IsOffTheRecordCachePath(context->GetCachePath());
      Log("media permission %s: camera=%d microphone=%d allowed this time%s",
          LogAddress(offTheRecord, _mediaSiteURL).c_str(), (asked & DewMediaCamera) != 0, (asked & DewMediaMicrophone) != 0,
          granted == asked ? "" : " (refused: the engine didn't grant it)");
    } else if (!self.mediaPreapproved) {
      // Chrome must know before the page does: CEF's answer alone leaves its camera / microphone permission at "ask",
      // so the page sees no devices (enumerateDevices without ids or names: Meet's "Mic not found"), and
      // navigator.permissions says "prompt".
      [engine recordMediaDecision:all
                            kinds:_mediaAskKinds
                          siteURL:_mediaSiteURL
                          context:context
                         remember:remember
                          profile:browser.profileKind
                        profileID:browser.profileIdentifier];
    }
  }
  _media->Continue(all ? _mediaRequested : 0);
  _media = nullptr;
  _onCancel = nil;  // answered: nothing to take back
  if (all && _mediaGranted) {
    _mediaGranted(_mediaKinds);
  }
  _mediaGranted = nil;
}

- (void)setDisplayCaptureRequest:(uint64_t)request hints:(NSDictionary<NSString*, id>*)hints {
  _displayRequest = request;
  _displayHints = request && hints ? [hints copy] : nil;
}

// Patch 0053: answered with the source the person picked instead of CefMediaAccessCallback (the engine took the
// request, so the callback's Continue would do nothing). A choice the engine refuses refuses the page.
- (BOOL)respondShareKind:(NSInteger)kind page:(NSInteger)page sound:(BOOL)sound {
  if (_kind != DewPromptKindMediaCapture || !_displayRequest || ![self begin]) {
    return NO;
  }
  const int64_t share = dew::DisplayCaptureChoose(_displayRequest, (int)kind, (int)page, sound);
  if (share < 0 && _media) {
    _media->Continue(0);
  }
  _media = nullptr;
  _onCancel = nil;
  if (share > 0 && _mediaGranted) {
    _mediaGranted(DewMediaScreenVideo | (sound ? DewMediaScreenAudio : 0));
  }
  _mediaGranted = nil;
  Log("screen share request %llu: kind=%ld page=%ld sound=%d -> %lld", (unsigned long long)_displayRequest, (long)kind,
      (long)page, sound, (long long)share);
  return share > 0;
}

- (void)cancel {
  void (^cancelled)(void) = nil;
  if (!_hasResponded) {
    cancelled = _onCancel;
  }
  _onCancel = nil;
  switch (_kind) {
    case DewPromptKindHTTPAuth:
      [self respondUsername:nil password:nil];
      break;
    case DewPromptKindCertificateError:
      [self respondProceed:NO];
      break;
    case DewPromptKindClientCertificate:
      [self respondSelectedIndex:-1];
      break;
    case DewPromptKindFileChooser:
      [self respondFileURLs:nil];
      break;
    case DewPromptKindExternalProtocol:
      [self respondOpen:NO remember:NO];
      break;
    case DewPromptKindMediaCapture:
      [self respondMediaAllowed:0 remember:NO];
      break;
  }
  if (cancelled) {
    cancelled();
  }
}

- (void)dealloc {
  if (!_hasResponded) {
    [self cancel];
  }
}
@end

// MARK: - Extension install request

@implementation DewExtensionInstallRequest {
  void (^_handler)(BOOL);
}

- (instancetype)initWithID:(NSString*)identifier
                      name:(NSString*)name
                      icon:(NSData*)icon
               permissions:(NSArray<NSString*>*)permissions
                   handler:(void (^)(BOOL))handler {
  if ((self = [super init])) {
    _extensionID = [identifier copy];
    _name = [name copy] ?: identifier;
    _iconPNG = [icon copy];
    _permissions = [permissions copy] ?: @[];
    _handler = [handler copy];
  }
  return self;
}

- (void)respondInstall:(BOOL)install {
  if (_hasResponded) {
    return;
  }
  _hasResponded = YES;
  if (_handler) {
    _handler(install);
  }
  _handler = nil;
}

- (void)dealloc {
  if (!_hasResponded && _handler) {
    _handler(NO);
  }
}
@end

// MARK: - Downloads

@implementation DewDownload {
  uint32_t _cefId;
  char _guid[64];  // Chromium's download GUID (patch 0007), empty until known
}

- (instancetype)initWithIdentifier:(uint32_t)identifier {
  if ((self = [super init])) {
    // Chromium's number is only unique in its profile: the app's is the engine's own (main thread only).
    static NSInteger next = 0;
    _cefId = identifier;
    _identifier = ++next;
    _suggestedFilename = @"";
    _failureReason = @"";
    _mimeType = @"";
    _totalBytes = -1;
  }
  return self;
}

- (void)updateFromItem:(CefRefPtr<CefDownloadItem>)item {
  _url = ToURL(item->GetURL());
  NSString* name = ToNS(item->GetSuggestedFileName());
  if (name.length) {
    _suggestedFilename = name;
  }
  NSString* mime = ToNS(item->GetMimeType());
  if (mime.length) {
    _mimeType = mime;
  }
  NSString* path = ToNS(item->GetFullPath());
  if (path.length) {
    _destination = [NSURL fileURLWithPath:path];
  }
  _receivedBytes = item->GetReceivedBytes();
  _totalBytes = item->GetTotalBytes() > 0 ? item->GetTotalBytes() : -1;
  if (item->IsComplete()) {
    _state = DewDownloadStateCompleted;
  } else if (item->IsCanceled()) {
    _state = DewDownloadStateCancelled;
  } else if (item->IsInterrupted()) {
    _state = DewDownloadStateFailed;
    _failureReason = [NSString stringWithFormat:@"interrupted (%d)", (int)item->GetInterruptReason()];
  } else if (item->IsPaused()) {
    _state = DewDownloadStatePaused;
  } else {
    _state = DewDownloadStateInProgress;
  }
}

- (void)setSuggestedName:(NSString*)name {
  if (name.length && !_suggestedFilename.length) {
    _suggestedFilename = [name copy];
  }
}

- (void)cancel {
  if (_itemCallback) {
    _itemCallback->Cancel();
  }
}

- (void)pause {
  if (_itemCallback) {
    _itemCallback->Pause();
  }
}

- (void)resume {
  if (_itemCallback) {
    _itemCallback->Resume();
  }
}

- (void)applyDangerType:(int)type {
  // download::DownloadDangerType: 5 = UNCOMMON_CONTENT; any other type that waits for the user is a threat.
  const DewDownloadDanger danger = _state != DewDownloadStateInProgress ? DewDownloadDangerNone
                                  : type <= 0                        ? DewDownloadDangerNone
                                  : type == 5                        ? DewDownloadDangerUncommon
                                                                     : DewDownloadDangerDangerous;
  if (danger != _danger) {
    Log("download %u: %s (Safe Browsing danger type %d)", _cefId,
        danger == DewDownloadDangerNone ? "not flagged" : "flagged, waiting for keep or delete", type);
  }
  _danger = danger;
}

- (void)refreshDanger {
  if (!_guid[0] && dew::DownloadDangerSupported()) {
    DangerExports().guid((int)self.browserIdentifier, _cefId, _guid, sizeof(_guid));
  }
  [self applyDangerType:_state == DewDownloadStateInProgress && _guid[0] ? DangerExports().dangerType(_guid) : 0];
}

- (DewDownloadRefresh)refreshFromChrome {
  int64_t info[6] = {};
  if (!_guid[0]) {
    return DewDownloadRefreshUnchanged;
  }
  if (!DangerExports().info(_guid, info)) {
    // No loaded profile has it any more (e.g. its private profile closed, which deletes its downloads).
    _state = DewDownloadStateCancelled;
    _danger = DewDownloadDangerNone;
    return DewDownloadRefreshGone;
  }
  const DewDownloadState was = _state;
  const int64_t received = _receivedBytes, total = _totalBytes;
  const DewDownloadDanger danger = _danger;
  switch (info[0]) {
    case 1: _state = DewDownloadStateCompleted; break;
    case 2: _state = DewDownloadStateCancelled; break;
    case 3:
      _state = DewDownloadStateFailed;
      _failureReason = [NSString stringWithFormat:@"interrupted (%d)", (int)info[5]];
      break;
    default: _state = info[1] ? DewDownloadStatePaused : DewDownloadStateInProgress; break;
  }
  _receivedBytes = info[2];
  _totalBytes = info[3] > 0 ? info[3] : -1;
  [self applyDangerType:(int)info[4]];
  const BOOL changed = _state != was || _receivedBytes != received || _totalBytes != total || _danger != danger;
  return changed ? DewDownloadRefreshChanged : DewDownloadRefreshUnchanged;
}

- (BOOL)keepDangerous {
  if (_danger == DewDownloadDangerNone || !_guid[0]) {
    return NO;
  }
  const bool kept = DangerExports().keep(_guid);
  Log("download %u: keep flagged file -> %s", _cefId, kept ? "kept" : "nothing to keep");
  if (kept) {
    _danger = DewDownloadDangerNone;  // no update follows if the page that started it closed (CEF stops reporting)
  }
  return kept;
}
@end
