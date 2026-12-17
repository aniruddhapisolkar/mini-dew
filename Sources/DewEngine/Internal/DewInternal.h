// Internal (C++/ObjC++) declarations for the DewEngine core. Never imported by Swift.
#pragma once

#import <Cocoa/Cocoa.h>

#include <functional>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_request_context.h"
#include "include/cef_request_handler.h"
#include "include/cef_dialog_handler.h"
#include "include/cef_permission_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_x509_certificate.h"
#include "include/views/cef_browser_view.h"
#include "include/views/cef_window.h"

#import <DewEngine/DewBrowser.h>
#import <DewEngine/DewEngineCore.h>
#import <DewEngine/DewBlockedPages.h>
#import <DewEngine/DewTypes.h>

// Process-message names shared with the renderer (Sources/Helper/helper_app.mm).
#define DEW_MSG_SCRIPT "dew.msg"            // [name, body]
#define DEW_MSG_FOCUS "dew.focus"           // [editable(bool), media(bool): a video, audio or a player holding one]
#define DEW_MSG_MEDIA "dew.media"           // [audible, hasVideo, inPiP, protected video, the frame's media session as JSON or ""]
#define DEW_MSG_MEDIA_CONTROL "dew.mediactl"  // browser → frame ["play" | "pause" | "next" | "previous", the session's document id]: the player card's button; another document in the frame by then ignores it
#define DEW_MSG_COLORS "dew.colors"         // [themeColor css or "", bgColor css or "", MIME type, classic scrollbar width CSS px (negative: on the left), at the top "1" / "0"]
#define DEW_MSG_SCRIPTS_UPDATE "dew.scripts" // [version, list]
#define DEW_MSG_POPUP_TARGET "dew.popuptarget"  // [tabId, windowId]
#define DEW_MSG_EDITED "dew.edited"         // [] the user changed a field of the frame (trusted input event)
#define DEW_MSG_PROCESS "dew.pid"           // browser → frame [query]; frame → browser [query, renderer pid]
#define DEW_MSG_CONTENT "dew.content"       // browser → main frame [generation] at its commit; frame → browser [generation, renderer pid] once that document reached DOMContentLoaded
#define DEW_MSG_PING "dew.ping"             // browser → main frame [id] after a person's input; frame → browser [id, renderer pid] (its main thread is free)
#define DEW_MSG_MAIN_FRAME_RATE "dew.hz"  // browser → frame [fullRate(bool)]: High refresh rate changed (patch 0027)
#define DEW_MSG_NO_DEW "dew.nodew"         // browser → frame [site(string), browser(int)]: "Run this page without Dew"'s site for that page, "" off (developer mode)
#define DEW_MSG_SHOWN "dew.shown"           // browser → frame [shown(bool)]: Dew shows the page (`setVisible`); also at frame attach
#define DEW_MSG_SPECULATIVE_PRELOAD "dew.speculative"  // browser → frame [speculative(bool)]: hidden command-bar preload active; cleared permanently on adoption
#define DEW_MSG_NATIVE_FORM_SIGNAL "dew.nfs"  // main frame → browser [state]: patch 0026's native path in its renderer, at each document of a page running the field scripts (diagnostics)
#define DEW_MSG_LANG_SAMPLE "dew.langSample"  // browser → main frame [query]; frame → browser [query, ok, json]: CDP-free PageLanguageSample for the translator's offer
#define DEW_MSG_INSTALL_FIELD_SCRIPT "dew.installFieldScript"  // browser → main frame [query, name, preludeName, preludeSource, source]; frame → browser [query]: install field script via helper so native rebind handles stay helper-owned
#define DEW_MSG_PASSWORD_STREAM "dew.pwStream"      // browser → main frame [query]; frame → browser [query, ok(bool), streamToken]: probe renderer-owned stream nonce for unreported-form Dew Agent fills
#define DEW_MSG_PASSWORD_DISPATCH "dew.pwDispatch"  // browser → target frame [query, payloadJSON, token, frameOrigin, pageOrigin, docNonce, deadlineNs]; frame → browser [query, ok(bool), resultJSON]: private exact-frame password dispatch (no window.postMessage relay)
#define DEW_MSG_AUTOFILL_DISPATCH "dew.afDispatch"  // browser → target frame [query, payloadJSON, token, frameOrigin, pageOrigin, docNonce, deadlineNs]; frame → browser [query, accepted(bool), wrote(bool)] when query > 0: private exact-frame autofill dispatch
#define DEW_MSG_FIELD_RETIRE "dew.fieldRetire"      // subframe → browser [docNonce, retiringNonce]: retire field bindings matching old context nonce on subframe context release
#define DEW_MSG_ARM_ANCESTORS "dew.armAncestors"      // subframe → browser [requestId]: lazily arm cross-origin intermediate ancestor subframes for offset relays (patch 0056)
#define DEW_MSG_ARM_SUBFRAME "dew.armSubframe"        // browser → subframe [requestId, childFrameId]: arm zero-JS intermediate ancestor subframe for offset relays (patch 0056)
#define DEW_MSG_ARM_SUBFRAME_ACK "dew.armSubframeAck" // subframe → browser [requestId, childFrameId]: ancestor subframe is armed and ready to relay offsets (patch 0056)
#define DEW_MSG_ANCESTORS_ARMED "dew.ancestorsArmed"  // browser → subframe [requestId]: all remote intermediate ancestors are armed; re-post active offset (patch 0056)
// Browser → main frame [ticket, query, scale, viewport width, height, actual width, fitted, previous fitted CSS width].
// Main frame → browser [ticket, query, status, client width, content width, scale, width-query change, observing, CSS width].
// Query 0 stops the ticket (browser), or asks for a recheck or reports pagehide (renderer, distinguished by observing).
#define DEW_MSG_PAGE_WIDTH_FIT "dew.pageWidthFit"
// Browser → main frame [seq] → browser [seq, rendered]: acknowledges a rendered frame after a divider resize.
#define DEW_MSG_RESIZE_ACK "dew.resizeAck"

/// Measures a decoded top strip (8-bit RGBA, `width` × `height`, rows top to bottom, in sRGB) for the toolbar band,
/// leaving out `gutterLeft` / `gutterRight` device pixels (a classic scrollbar); `scale` = device pixels per point. Nil
/// when too narrow to measure.
DewTopEdge* DewMeasureTopEdge(const uint8_t* rgba, size_t width, size_t height, size_t gutterLeft, size_t gutterRight,
                                      double scale);

namespace dew {

/// The base every Chromium page paints over where its document paints nothing (Hacker News's sides, plain text):
/// opaque white, as in Chrome, for every browser, popup and the process. A page's own background covers it, and a
/// `color-scheme: dark` page gets Chromium's dark canvas over it. Never a page's color: Chromium keeps a browser's
/// base for its whole life and copies it into the popups it opens, so one dark page would gray every later page there.
inline cef_color_t PageBaseColor() {
  return CefColorSetARGB(255, 255, 255, 255);
}

void Log(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
// Tests: dew-engine.log rotates past `bytes` (0: back to the default 10 MB).
void SetLogLimitForTesting(off_t bytes);
std::string ToStd(NSString* s);
NSString* ToNS(const CefString& s);
NSURL* _Nullable ToURL(const CefString& s);
// The stand-in `url` opens instead of itself (`DewBlockedPages.h`), read as Chromium reads the address (any case,
// escapes, view-source:), or nil to open it as it is.
NSURL* _Nullable BlockedPageStandIn(NSURL* _Nullable url);
// A New Tab page (`DewIsEngineNewTabPage`), read the same way.
bool IsEngineNewTabPage(NSURL* _Nullable url);
double NowMs();
// Launch marks (DEW_LAUNCH_MARKS=1): `dew launch: <name> <ms since process start> ms` on stderr, once per name, the same
// line as the app's LaunchMarks. Any thread. Off: one cached getenv check, nothing printed.
void LaunchMark(const char* name);
bool LaunchMarksOn();
// Launch marks, on only: Chromium request contexts made (the account's and the profiles' CreateContext calls; not the
// private-workspace one) and the ms they took on the main thread.
void LaunchNoteContextMade(double ms);
NSDictionary* LaunchEngineStats();
// A page's synthetic activation is running while one of Dew's text fields has the keys (`-[DewBrowser makeChromeLastActive]`):
// the window refuses the page's focus for it (`-[DewEngineCore holdsPageFocus]`).
BOOL DewPageFocusHeld(void);
// Chromium patch 0007's download exports (Safe Browsing verdicts) are in the loaded CEF framework.
bool DownloadDangerSupported();
// Chromium patch 0009's exports: a hidden page freed in place, keeping its history (all null without the patch;
// `discard` needs WebContentsDiscard, which the engine enables when it finds them). UI thread only.
struct PageDiscardExports {
  bool (*supported)() = nullptr;           // WebContentsDiscard is on
  int (*discard)(int browserID) = nullptr;  // 1 discarded, 0 refused, -1 unknown browser
  int (*wasDiscarded)(int browserID) = nullptr;
  bool (*loadIfNecessary)(int browserID) = nullptr;
};
const PageDiscardExports& PageDiscard();
// Chromium patch 0011's exports: <select> and other popups drawn in the page instead of a native menu, while held (all
// null without the patch). UI thread only.
struct PopupsInPageExports {
  int (*hold)(int browserID) = nullptr;  // the hold's id; 0 no native popups on this platform; -1 unknown browser
  void (*release)(int hold) = nullptr;
};
const PopupsInPageExports& PopupsInPage();
// Chromium patch 0012's export: the page's Annotated Page Content (null without the patch). UI thread only; `done`
// runs once on the UI thread with the serialized proto, or an error.
struct PageContentExports {
  int (*get)(int browserID, int flags, void (*done)(void* context, const char* data, size_t size, double ms, const char* error),
             void* context) = nullptr;  // 1 started, -1 unknown browser
};
const PageContentExports& PageContent();
// Chromium patch 0013's exports: extension action state (setIcon / setBadgeText / setBadgeBackgroundColor /
// setBadgeTextColor / setTitle) as Chrome's toolbar would draw it, and a callback on each change (null without the
// patch: the action state is the manifest's). UI thread only.
struct ExtensionActionExports {
  // The change callback: the extension and the CEF browser id of the page whose state changed (0 = its default).
  void (*setCallback)(void (*callback)(const char* extensionID, int browserID)) = nullptr;
  bool (*watch)(int browserID) = nullptr;  // forward the changes of that page's profile (once per profile)
  bool (*state)(int browserID, const char* extensionID,
                void (*done)(void* context, const char* title, const char* badgeText, uint32_t badgeBackground,
                             uint32_t badgeTextColor, bool visible, const uint8_t* iconPNG, size_t iconPNGSize),
                void* context) = nullptr;
};
const ExtensionActionExports& ExtensionAction();
// Starts forwarding extension action changes of that page's profile to the engine delegate (with patch 0013).
void WatchExtensionActions(int browserID);
// Chromium patch 0017's exports: a click on an extension's action and chrome.action.openPopup() without Chrome's toolbar
// (all null without the patch). UI thread only.
struct ExtensionClickExports {
  // chrome.action.openPopup(): the handler gets the page's CefBrowser id, the extension and its popup URL for the page;
  // it returns whether the popup will show, then answers once with `popupShown`.
  void (*setPopupHandler)(bool (*handler)(int requestID, int browserID, const char* extensionID,
                                          const char* popupURL)) = nullptr;
  bool (*popupShown)(int requestID, bool shown) = nullptr;
  // A click on the action, as Chrome's toolbar runs it (activeTab, blocked actions, action.onClicked): 0 done, 1 show
  // the popup, 2 the action toggles a side panel, -1 unknown page or extension.
  int (*run)(int browserID, const char* extensionID) = nullptr;
  // The popup URL for the page (action.setPopup's, else the manifest's; "" with none): false if unknown.
  bool (*popupURL)(int browserID, const char* extensionID, char* out, size_t outSize) = nullptr;
};
const ExtensionClickExports& ExtensionClickPatch();
// Registers the engine's chrome.action.openPopup() handler with patch 0017 (logs its absence). After CefInitialize.
void InstallExtensionPopupHandler();
// The loaded CEF framework's image, for the Dew patches' exports (null if it isn't loaded).
void* FrameworkImage();
// Pending patch 0054 (DewThirdPartyCookies.mm): all its exports are there.
bool ThirdPartyCookiesPerSiteSupported();
// Registers the refused-storage-access signal with patch 0054 (once; no-op without it). After CefInitialize.
void InstallStorageAccessSignals();
// Patch 0054's login pop-up rule for a pop-up opened by a click on a page at `openerURL` (no-op without the patch).
void WatchLoginPopup(int popupBrowserID, NSURL* _Nullable openerURL);
// A Dew patch's export in `image` by its name without the prefix: `dew_NAME` (DewPatchExports.h). Null with no image
// or no such export.
void* EngineExport(void* image, const char* name);
// EngineExport in the loaded framework (FrameworkImage).
void* EngineExport(const char* name);
// Registers the engine's device chooser and question handlers with Chromium patch 0018 (logs its absence). After
// CefInitialize.
void InstallSiteQuestionHandlers();
// Patch 0018's exports are in the loaded CEF framework.
bool SiteQuestionsSupported();
// Passkeys from a phone or a security key in the app's own UI (Chromium patch 0029, DewPasskeys.mm).
// Before CefInitialize: with the exports, tells renderers (DEW_ENGINE_PASSKEY_DIALOG) to let modal WebAuthn requests
// through to Chromium, whose dialog the app shows. DEW_ENGINE_NO_PASSKEY_DIALOG=1 leaves both off.
void PreparePasskeyDialog();
void InstallPasskeyDialogHandler();
// Dew's own passkey store (patch 0067): the store handler and the autofill handler.
void InstallPasskeyStoreHandler(bool wanted);
bool PasskeyStoreSupported();
bool PasskeyDialogSupported();
// Chromium patch 0069 (`dew_system_passkey_check_gate_v1`): without the browser passkey entitlement Chromium skips
// macOS's synchronous `isDeviceConfiguredForPasskeys` question at each WebAuthn request (DewPasskeys.mm).
bool SystemPasskeyCheckGateExported();
// Chromium patch 0052 (`dew_extension_private_pages_v1`): extensions allowed in incognito see private pages through
// Chrome's tabs and windows APIs. False without it: a popup on a private page gets a stand-in for it.
bool ExtensionsSeePrivatePages();
// Developer mode's "Run this page without Dew": the pages it's on for now, as a renderer's launch switch takes them
// ("<cef browser id>:<site>;…", "" for none), so a renderer started after it was turned on knows from its start.
std::string NoDewSitesSwitchValue();
constexpr char kNoDewSitesSwitch[] = "dew-no-dew-sites";
// Whether `identifier` is allowed in incognito, and active, in the separate profile `profileID`, as its last allow
// (`allowExtensionInIncognito:inIsolatedProfile:`) found it. False until one ran, and when it couldn't tell.
bool IsolatedExtensionAllowedInIncognito(NSString* profileID, NSString* identifier);
// Chromium patch 0086 (`dew_native_extension_manager_v2`, DewNativeExtensionManagerExports.mm): a profile's extensions
// listed, watched and managed with no hidden chrome://extensions page. UI thread only.
bool NativeExtensionManagerExported();
// The engine has patch 0086 and DEW_ENGINE_NO_NATIVE_EXT_MANAGER isn't set: the extension list, its changes and the
// enable / disable / uninstall / incognito calls are native, for the shared profile and every workspace's. Otherwise the
// hidden chrome://extensions pages, as before. Read once.
bool UseNativeExtensionManager();
// The extensions of the loaded profile at `profilePath` once its extension system is ready, as the hidden page's
// script listed them (DewNativeExtensionManager.h). Nil items and an error when it couldn't list (within 30 s).
void NativeExtensionList(NSString* profilePath,
                         void (^completion)(NSArray<NSDictionary*>* _Nullable items, NSString* _Nullable error));
// Runs patch 0086's `operation` (dew_extension_manager.h: 1 enable … 6 accept new permissions of `version`; for 3
// uninstall, `version` is the folder of a profile that must not have the extension, checked with the removal) on
// `identifier` in the loaded profile at `profilePath`. `status`: extmanager::OperationStatus, once (kOperationNotStarted
// with no answer within 30 s, the engine's job canceled then so it can't change the profile later).
// Returns the engine's job id (0 when it didn't start; `completion` has then been called).
uint64_t NativeExtensionOperate(NSString* profilePath,
                                NSString* identifier,
                                int operation,
                                NSString* _Nullable version,
                                void (^completion)(int status, NSString* _Nullable error));
// Cancels an engine job before it changes anything (its completion comes with kOperationCancelled); nothing once it did.
void NativeExtensionCancel(uint64_t job);
// Workspace removals sent and not answered (DewProfileExtensions.mm): all canceled on an account switch, and those whose
// extension is in the shared list again when a fresh one comes.
void CancelPendingWorkspaceRemovals();
void CancelWorkspaceRemovalsBackIn(NSSet<NSString*>* sharedIDs);
// Watches the loaded profile at `profilePath`: `changed` with extmanager::kWatchReady once its extension system is
// ready, then kWatchChanged for coalesced changes; kWatchEnded once when the profile went (the watch is over). Returns 0
// when it couldn't watch.
uint64_t NativeExtensionWatch(NSString* profilePath, void (^changed)(int event));
// Ends a watch: `changed` isn't called after this.
void NativeExtensionUnwatch(uint64_t watch);
// The open account's extension generation (DewExtensions.mm): bumped by every account switch
// (`forgetExtensionsOfProfiles`), so a reply asked for the last account's profiles is told apart and dropped.
uint64_t ExtensionAccountGeneration();
// Bumped each time a shared-profile list of the open account is applied: the workspace sync removes copies only after
// its own refresh advanced it (extmanager::SyncMayRemove).
uint64_t SharedExtensionListSerial();
// Chromium patch 0016's exports: extension priority leases instead of ExtensionServiceWorkerVoter (all null without the
// patch; the engine then keeps that voter). UI thread only.
struct ExtensionLeaseExports {
  int (*lease)(int browserID) = nullptr;  // extensions leased; 0 leases off or page not shown; -1 unknown browser
  bool (*state)(int* leased, int* boostedWorkers) = nullptr;  // false while leases are off
};
const ExtensionLeaseExports& ExtensionLease();
// How extension workers get priority in this engine, from the features it started with (a disabled feature wins over an
// enabled one): "lease" (patch 0016), "broad" (ExtensionServiceWorkerVoter) or "none". Set once at engine start.
NSString* ExtensionPriorityMode();
void SetExtensionPriorityMode(NSString* mode);
// Chromium patch 0010 is in the loaded CEF framework: a context whose cache_path is inside a profile's folder
// (<root>/<profile>/<name>) is a new off-the-record profile of that profile, not of the root's initial one, and nothing
// is written at that path. Without it CEF makes an off-the-record profile of the initial profile and creates the folder.
bool OffTheRecordOfProfileSupported();
// Chromium patch 0027 is in the loaded CEF framework: it exports dew_main_frame_full_rate_v1, which the renderer-side
// app calls to lift ThrottleMainFrameTo60Hz in its renderer ("High refresh rate", live). Never called in the browser
// process: looked up to decide whether the switch is live (`DewEngineSettings.liveMainFrameRate`).
bool MainFrameFullRateExported();
// Chromium patch 0036 (docs/engine-cef-patches/0036-evict-hidden-window-gpu-tiles.patch) is in the loaded CEF
// framework: it exports dew_hidden_gpu_evict_v1, enabling eviction of hidden ghost-window Viz surfaces and their
// IOSurface tiles (`--dew-evict-hidden-gpu`).
bool HiddenGpuEvictExported();
// Chromium patch 0041 (docs/engine-cef-patches/0041-park-hidden-ghost-compositor-and-reclaim.patch):
// parks idle hidden ghost-window ui::Compositor / Viz Display instances (`--dew-park-hidden-compositor`) and
// exports synchronous PartitionAlloc/Skia/malloc-zone memory reclamation after tab-close bursts.
bool ParkHiddenCompositorExported();
void ReclaimBrowserMemoryIfSupported();
bool EngineIsShuttingDown();
// Chromium patch 0042 (docs/engine-cef-patches/0042-block-hidden-autoplay.patch): blocks hidden background
// tabs from autoplaying media/AudioContext while leaving visible foreground autoplay untouched.
bool BlockHiddenAutoplayExported();
// Chromium patch 0073 (docs/engine-cef-patches/0073-autoplay-site-policy.patch): the AUTOPLAY content setting
// works: BLOCK nothing autoplays, ASK only muted media ("Silent only"), until the person interacts with the page.
bool AutoplaySitePolicyExported();
// Chromium patch 0057 (docs/engine-cef-patches/0057-devtools-dock-in-page.patch): DevTools may dock in the
// inspected page's own window, as in Chrome (its ⋮ Dock side menu shows). Turned on once after CefInitialize; false with
// an engine without it (DevTools keeps its own window) or `DEW_ENGINE_NO_DEVTOOLS_DOCK`.
bool EnableDevToolsDock();
bool DevToolsDockEnabled();
// Chromium patch 0057 (docs/engine-cef-patches/0057-devtools-dock-in-page.patch): docked
// DevTools passes its unhandled keys (⌘C, ⌘V…) to the page's key handler, and its right-click menu opens.
bool DevToolsDockedKeysSupported();
// Chromium patch 0057 (docs/engine-cef-patches/0057-devtools-dock-in-page.patch): marks a page
// (or clears its mark) so the DevTools opened for it afterwards is a window of its own, never docked, as Chrome's is for
// a pop-up window. Supported: the engine has the export. Set: false without it, or for a browser the engine doesn't know.
bool DevToolsOwnWindowSupported();
bool SetDevToolsOwnWindow(int browserId, bool ownWindow);
// Chromium patch 0087 (docs/engine-cef-patches/0087-ask-before-unload.patch): a page asked about leaving before
// Dew closes it, moves it to other cookies or ends it otherwise. PageHasBeforeUnload: 1 when a frame of the page has a
// beforeunload handler, 0 when none, -1 when the engine can't tell (no export, an unknown browser). AskBeforeUnload runs
// the page's handlers without closing it: a page that asks the person comes to OnBeforeUnloadDialog (not a reload), and
// `done` then runs once on the main thread, YES to leave; NO, without `done`, when the engine can't ask.
int PageHasBeforeUnload(int browserId);
bool AskBeforeUnload(int browserId, void (^done)(BOOL leave));
// Chromium patch 0044 (docs/engine-cef-patches/0044-external-pump-microsecond-schedule.patch): delivers external
// message pump delays with microsecond precision directly to DewMessagePump instead of rounding/truncating to integer ms.
bool InstallPumpScheduleUs(void (*_Nullable fn)(int64_t delay_us));
bool PumpScheduleUsExported();
// Chromium patch 0045 (docs/engine-cef-patches/0045-native-media-play-signal.patch): renderer helper registers a hidden
// v8::Private callback so Blink notifies Dew of shadow-root/detached HTMLMediaElement plays without wrapping attachShadow.
bool NativeMediaHookExported();
// Chromium patch 0048 (docs/engine-cef-patches/0048-single-profile-global-release.patch): allows releasing CEF's initial
// global RequestContext on an account switch so Dew can boot directly into the active account's profile directory without
// initializing an unused Default profile.
bool ReleaseGlobalRequestContextSupported();
bool ReleaseGlobalRequestContext();
// Chromium patch 0063 (docs/engine-cef-patches/0063-chrome-made-tabs-after-global-release.patch): a Browser
// Chrome makes itself (an extension's chrome.tabs.create) after 0048 released the global context takes its profile's
// context. Without it such a Browser crashes the app after an in-place account switch.
bool ChromeMadeBrowsersAfterGlobalReleaseSupported();
// Chromium patch 0055 (docs/engine-cef-patches/0055-fedcm-in-embedder.patch): FedCM's dialogs
// fall back to the bubble in Dew's windows, and its IdP pop-up can be told apart (`FedCmPopupOpening`, inside
// FedCmModalDialogView::ShowPopupWindow's OpenURLFromTab). FedCM on: the patch and no DEW_ENGINE_NO_FEDCM.
bool FedCmInEmbedderSupported();
bool FedCmEnabled();
bool FedCmPopupOpening();
// Chromium patch 0059 (docs/engine-cef-patches/0059-fedcm-bubble-in-narrow-pages.patch, after 0055): FedCM's
// bubble shows whole in a page narrower than it instead of hiding.
bool FedCmNarrowPagesSupported();
// Patch 0059's room handler: Chromium asks the page's delegate to widen the page for FedCM's chooser
// (`browser:fedcmChooserWantsWidth:`) and hears when the app withdraws that (`FedCmRoomWithdrawn`).
void InstallFedCmRoomHandler();
void FedCmRoomWithdrawn(int cefIdentifier, bool forGood);
// Chromium patch 0049 (docs/engine-cef-patches/0049-native-blink-passkey-gate.patch): enforces Dew's passkey gate
// natively in Blink instead of evaluating JS Proxy/getter traps in every frame's main world.
bool NativePasskeyGateExported();
// Chromium patch 0037 (docs/engine-cef-patches/0037-native-top-strip-copy.patch) is in the loaded CEF
// framework: it exports dew_copy_surface_region_v1, copying a DIP sub-rectangle (or GPU-downscaled thumbnail)
// directly from RenderWidgetHostView::CopyFromSurface without full-viewport PNG/base64/CDP readback.
using SurfaceCopyCallback = void (*)(void* ctx,
                                     const uint8_t* rgba,
                                     int width,
                                     int height,
                                     int surfacePixelWidth);
bool CopySurfaceRegionSupported();
bool CopySurfaceRegion(int browserID,
                       int srcX,
                       int srcY,
                       int srcW,
                       int srcH,
                       int outW,
                       int outH,
                       int timeoutMs,
                       void* ctx,
                       SurfaceCopyCallback callback);
// Chromium patch 0026 (docs/engine-cef-patches/pending/0026-COVERAGE.md) is in the loaded CEF framework: it exports
// dew_native_form_signal_v1, which the renderer-side app (Sources/Helper) calls to have Blink's form signal wake the
// field detector's watch. Looked up here only to report it (`debugInfo`); never called in the browser process.
bool NativeFormSignalExported();
// Patch 0026 v2: the framework also exports dew_native_form_signal_v2, whose
// narrow mode the renderers switch on by name unless DEW_ENGINE_FORM_SIGNAL=v1. Looked up only to report it (the
// engine log, `debugInfo`).
bool NativeFormSignalV2Exported();
// 0040 (0026 v3): coalesced narrow signal + skipping Chrome's own AutofillAgent dynamic extraction when Dew owns autofill.
bool NativeFormSignalV3Exported();
// 0051 (0026 v4): fast coalesced Blink candidate classification (no QuerySelectorAll, no single-field non-candidate form false latch).
bool NativeFormSignalV4Exported();
// 0056: native Blink print hold (window.print held in C++ while hidden).
bool NativePrintHoldExported();
// 0056: native Blink hooks for broken-link repair, trusted input, print hold, and media wake (zero-JS subframe bootstrap).
bool NativeSubframeBootstrapExported();
// 0058: native Document::open() form-reset callback export (dew_set_form_reset_callback_v1).
bool NativeFormResetExported();
// The 0026 filter this run's renderers are asked for: "v2" (narrow) on an engine with v2 unless DEW_ENGINE_FORM_SIGNAL=v1,
// else "v1". What a renderer took is in its own report (`dew.nfs`); the off-switches (DEW_ENGINE_NO_NATIVE_FORM_SIGNAL,
// no 0026) are reported on their own.
const char* NativeFormSignalFilter();
// Chromium patch 0033 (docs/engine-cef-patches/pending) is in the loaded CEF framework: Chrome's "Allow this time".
// dew_permission_prompt_allow_once_v1 makes a prompt's next ACCEPT AcceptThisTime (its kinds permitting);
// dew_media_allow_once_v1 / dew_media_allowed_once_v1 grant and read camera / microphone one-time grants
// (OneTimePermissionProvider: in memory, never in prefs, ended by Chrome). All three, or none (an older engine).
bool AllowOnceSupported();
// Chromium patch 0053 (docs/engine-cef-patches/pending): screen sharing picked in the app (DewDisplayCapture.mm). All six
// exports, or none; DEW_ENGINE_NO_SCREEN_SHARE_PICKER=1 turns it off (the earlier card: CEF shares the first screen).
bool DisplayCaptureSupported();
// Sets the engine's share handler (after CefInitialize, on the main thread).
void InstallDisplayCaptureHandler();
// Inside the client's OnRequestMediaAccessPermission: the getDisplayMedia request being asked (0: not one, no patch).
uint64_t DisplayCaptureCurrentRequest();
// The page's hints for request `request` (the export's JSON), nil when gone.
NSDictionary<NSString*, id>* _Nullable DisplayCaptureHints(uint64_t request);
// Answers `request` with a source (kind 1 page `pageBrowser`, 2 window, 3 screen): the share's id, 0 when the request
// was gone or answered, -1 when the engine refused the choice (unknown page, macOS's picker off).
int64_t DisplayCaptureChoose(uint64_t request, int kind, int pageBrowser, bool sound);
bool DisplayCaptureStop(uint64_t share);
bool DisplayCaptureSwitch(uint64_t share, int pageBrowser);
// Arms prompt `promptId`'s next ACCEPT as this time only; false (nothing changed) without the patch, for a prompt gone,
// or one with a kind Chrome can't grant once.
bool ArmPromptAllowOnce(uint64_t promptId);
// Grants `kinds` (camera / microphone) once for `siteURL` in `browser`'s profile; the kinds granted (none on failure).
DewMediaKinds MediaAllowOnce(CefRefPtr<CefBrowser> browser, const std::string& siteURL, DewMediaKinds kinds);
// The camera / microphone `siteURL` has as a one-time grant now in `browser`'s profile (none without the patch).
DewMediaKinds MediaAllowedOnce(CefRefPtr<CefBrowser> browser, const std::string& siteURL);
// The name of a private page's context's cache_path, in its profile's folder (`kOffTheRecordFolderPrefix` + serial).
extern NSString* const kOffTheRecordFolderPrefix;
// A context's cache_path is an off-the-record profile's: empty (a child of the initial profile), or a private page's
// in its profile's folder (patch 0010).
bool IsOffTheRecordCachePath(const CefString& path);
// A private page's profile id is "<parent>/<page id>" when its workspace is on an isolated profile (`CEFBrowserEngine.
// coreProfile`): that parent's id, nil for a child of the shared profile.
NSString* _Nullable OffTheRecordParentID(NSString* _Nullable profileID);
// A browser whose request context is off the record (a private page's, or one Chrome created in it): the engine log
// leaves out its URLs, origins, console text and downloads' files (DewClient.mm).
bool IsOffTheRecord(DewBrowser* _Nullable b, CefRefPtr<CefBrowser> browser);
// dew-engine.log stays on disk in every build: a published build writes only the site of a page address, a
// development build the whole of it (as it writes a page's console only in development builds).
#if DEBUG
constexpr bool kEngineLogFullAddresses = true;
#else
constexpr bool kEngineLogFullAddresses = false;
#endif
// A page address (URL, origin, failed or popup URL) as dew-engine.log writes it, through `LogAddressForm`.
std::string LogAddress(bool offTheRecord, const CefString& url);
// "(private)" for an off-the-record browser; else the whole address when `fullAddress`; else its site: scheme, host and
// a port that isn't the scheme's default ("https://accounts.google.com", "http://127.0.0.1:8080"), no user name, path,
// query or fragment. Other schemes: "chrome-extension://<id>", "file://" (no path), "data:<media type>" (no payload),
// "about:blank", "blob:<inner site>", "mailto:" (nothing after the scheme); "(not a URL)" without a scheme.
std::string LogAddressForm(const std::string& url, bool offTheRecord, bool fullAddress);
// A download's file as the log shows it: "(private)" off the record; a published build keeps only its extension
// ("(file).pdf"), its name often being the page's own (a statement, an invoice).
std::string LogFile(bool offTheRecord, const std::string& path);
std::string LogFileForm(const std::string& path, bool offTheRecord, bool fullPath);
// The site Chrome keys camera / microphone permission by ("https://meet.google.com/"): the origin of a page's
// top-level URL; empty for anything but http(s).
std::string MediaSiteURL(NSURL* _Nullable url);

// Right before CefShutdown: Chromium's occlusion checker runs no more occlusion updates (they read Chromium's content
// client, which CefShutdown frees). Returns the checker for `ScheduleOcclusionUpdateForQuitTest`, nil without one.
id _Nullable QuietOcclusionCheckerForShutdown(void);
// Quit test (DEW_ENGINE_TEST_OCCLUSION_AFTER_SHUTDOWN): after CefShutdown, asks `checker` for an occlusion update as a
// window closing then does, and runs the main run loop for 100 ms, so a pending update would run now.
void ScheduleOcclusionUpdateForQuitTest(id _Nullable checker);

// External message pump integrated with the main CFRunLoop (common modes).
void PumpInstall(bool has_patch_0022 = false);  // before CefInitialize
void PumpSetRunning(bool running);    // true after CefInitialize, false before CefShutdown
void PumpScheduleWork(int64_t delay_ms);  // any thread
void PumpDrain(double seconds);       // run CEF work for up to |seconds| (shutdown)
// PumpDrain that stops as soon as |done| (checked after each turn and run-loop pass) is true; returns whether it was.
bool PumpDrainUntil(double seconds, bool (^_Nullable done)(void));
// Main thread (cold launch): run bounded pump slices (without spinning CFRunLoop) until |done| returns true or |max_ms| elapses.
bool PumpUntil(double max_ms, bool (^done)(void));
// Main thread (cold launch): run up to 2 pump slices capped at |max_ms| ms so newly created browsers dispatch
// renderer spawn and initial navigation before main-window SwiftUI setup blocks the main thread.
void PumpLaunchKick(double max_ms);
// Main thread, once the quit starts: from then on each pump turn notes whether it ended inside its slice (before, turns
// note nothing, so browsing does no extra work).
void PumpWatchQuit();
// Main thread (quit): the last turn since PumpWatchQuit ended inside its slice, so Chromium's UI thread had no immediate
// task left, and none has been posted since (a post asks the pump for work). Delayed tasks don't count.
bool PumpQueueLooksEmpty();
uint64_t PumpWorkCount();
// Launch marks: every pump turn's total ms (0 when off), count and longest since the process started.
void PumpLaunchTotals(double* ms, uint64_t* count, double* max_ms);
uint64_t PumpScheduleCount();
NSDictionary* PumpStatus();           // main thread: reads counters and activity without installing observers or resetting stats
NSDictionary* PumpStats();            // main thread: turn durations, wake reasons, waits after full slices (perf suites)
bool PumpInWork();                    // any thread: a CefDoMessageLoopWork is running
bool PumpReentered();                 // any thread: a pump call came during it and was deferred

// Freeze heartbeat (DewPumpWatch.mm): the pump's active-turn record, read by a background watchdog that reports a turn
// running past 2 s to dew-engine.log. Calls from the pump are main-thread; the pipe's from its sender.
void PumpWatchInstall(CFRunLoopRef main_loop);  // main thread, before the first turn
void PumpWatchStart();
void PumpWatchStop();
void PumpWatchTurnBegin(uint64_t start_ticks, const char* wake);  // `wake`: a static name
void PumpWatchTurnEnd(uint64_t start_ticks, uint64_t end_ticks);
void PumpWatchNoteDeferred();
void PumpWatchPipeWriteBegin(const std::string& method, size_t bytes);
void PumpWatchPipeWriteEnd(const std::string& method, size_t bytes);
NSDictionary* PumpWatchStats();  // any thread
// Shared with the main-thread freeze recorder (DewMainFreeze.mm), read off the main thread once installed.
namespace pumpwatch {
class Images;
}
const pumpwatch::Images& PumpWatchImages();
thread_act_t PumpWatchMainThread();
uintptr_t PumpWatchMainStackTop();
// dladdr's names for sampled stacks (the first address of each is a pc, the rest return addresses), waited for at most a
// second on a thread of its own; `missing` set when they didn't come in time.
std::map<uintptr_t, std::string> PumpWatchSymbolNames(const std::vector<std::vector<uintptr_t>>& samples, bool* missing);
// What those lookups took: {count, missed (past the second), busy (an earlier one still running), lastMs, longestMs}.
NSDictionary* PumpWatchSymbolLookups();  // any thread
bool PumpWatchCurrentTurn(uint64_t* start_ns, const char** wake);  // any thread: false when no pump turn is running
uint64_t PumpWatchTurnsEnded();                                    // any thread
std::string PumpWatchLoopModes();                                  // any thread: "depth 1: default"

// Main-thread freeze recorder (DewMainFreeze.h/.mm): a freeze is the main thread going 250 ms without passing a run-loop
// checkpoint while awake. Installed and started with the pump heartbeat, which forwards its run-loop activities.
void MainFreezeInstall(CFRunLoopRef main_loop);  // main thread, from PumpWatchInstall (before its observer)
void MainFreezeStart();
void MainFreezeStop();
void MainFreezeCheckpoint(CFRunLoopActivity activity);  // main thread: the heartbeat's observer
NSDictionary* MainFreezeStats();                        // any thread
void MainFreezeSetHandler(void (^handler)(NSDictionary* record));  // called on the recorder's thread, once a record
void MainFreezeResetBudgetForTesting();
// dew-engine.log's path (empty before the engine has one).
std::string LogPath();
// Off the main thread (the freeze watchdog): `lines` into dew-engine.log, waiting at most a second for its lock; past
// that, appended to `path` directly (the lock's holder may be the thread that is stuck).
void LogLinesBounded(const std::vector<std::string>& lines, const std::string& path);

class Client;
class BrowserViewDelegate;
class GhostWindowDelegate;

using DevToolsCallback = std::function<void(bool success, const std::string& json)>;

// Browser-level DevTools protocol client over an in-process pipe (--remote-debugging-pipe).
class BrowserPipe {
 public:
  static BrowserPipe* Get();
  // Must be called before CefInitialize. Returns false if fds 3/4 can't be used.
  bool Prepare();
  bool IsReady() const { return ready_; }
  void Start();  // after CefInitialize
  void Send(const std::string& method, const std::string& params_json, const std::string& session_id,
            DevToolsCallback callback);
  using EventHandler = std::function<void(const std::string& method, const std::string& params_json,
                                          const std::string& session_id)>;
  void AddEventHandler(EventHandler handler) { event_handlers_.push_back(std::move(handler)); }
  void Shutdown();

 private:
  void OnMessage(const std::string& json);
  bool ready_ = false;
  int write_fd_ = -1;  // we write -> chromium reads (fd 3)
  int read_fd_ = -1;   // chromium writes (fd 4) -> we read
  int next_id_ = 1;
  std::map<int, DevToolsCallback> pending_;
  std::vector<EventHandler> event_handlers_;
  NSThread* _Nullable reader_ = nil;
};

}  // namespace dew

@class DewEngineCore;

// MARK: - Engine internals

/// Account switch: the extension states and pending jobs of the last account's isolated profiles go (DewProfileExtensions).
void DewForgetProfileExtensionStates(void);

@interface DewEngineCore ()
+ (nullable DewEngineCore*)current;
/// Set when shutdown starts: new Chrome-created browsers are closed immediately.
@property(nonatomic, readonly) BOOL isQuitting;
/// Quitting or shut down (`isQuitting` without an account switch).
@property(nonatomic, readonly) BOOL isShuttingDown;
/// Shutdown step 1: close every browser (ours + Chrome-created). Returns YES when Chromium has torn everything down
/// (no live CefBrowser, no ghost CefWindow); call repeatedly while pumping.
- (BOOL)shutdownStepQuiescent;
/// Final shutdown step: CefShutdown (skipped with a log line if Chromium objects are still alive).
- (void)shutdownFinish;
/// Dew's values of the Chromium UI prefs again, in every loaded profile (their observers call it).
- (void)applyChromiumUIOffToLoadedProfiles;
/// Works out `passwordSavingControllers` again (the Chromium UI prefs' observers call it).
- (void)checkPasswordSavingControllers;
@property(nonatomic, readonly) DewEngineSettings* settings;
- (CefRefPtr<CefRequestContext>)requestContextForKind:(DewProfileKind)kind profileID:(nullable NSString*)profileID;
/// Like -requestContextForKind:profileID: but never creates an incognito context (nullptr when it has no browser):
/// cookie / data calls on a private page that is gone must not bring up a new, empty OTR profile.
- (CefRefPtr<CefRequestContext>)existingRequestContextForKind:(DewProfileKind)kind profileID:(nullable NSString*)profileID;
/// An isolated profile deleted (`-deleteProfileData:…`): its folder goes at the next launch, before Chromium opens it (it
/// keeps a loaded profile's files open until it quits), and it's left out of `loadedIsolatedProfileIDs`. A page created
/// in it again (`deleted` NO) keeps it.
- (void)setProfileFolder:(nullable NSString*)profileID deleted:(BOOL)deleted;
/// Off-the-record contexts alive now (one per private page / opener group).
@property(nonatomic, readonly) NSInteger liveIncognitoContextCount;
/// A browser left the registry (closed / never created): per-profile bookkeeping (Chrome's last-active browser).
- (void)browserUnregistered:(DewBrowser*)browser;
/// Of the camera / microphone in `kinds` (none for screen sharing), those Chrome holds at `value` for the page's site
/// (`siteURL`, `dew::MediaSiteURL`; the profile's default when the site has no setting of its own).
- (DewMediaKinds)mediaKinds:(DewMediaKinds)kinds
                    setTo:(DewContentSettingValue)value
                  siteURL:(const std::string&)siteURL
                  context:(CefRefPtr<CefRequestContext>)context;
/// Bumped whenever the app sets the site's camera / microphone in the profile (Website settings), whatever the value.
- (NSUInteger)mediaSettingRevisionForSite:(const std::string&)siteURL
                                  profile:(DewProfileKind)kind
                                profileID:(nullable NSString*)profileID;
/// The person's answer to a camera / microphone prompt for `kinds`, recorded where Chrome reads it (pages read it for
/// device names and ids, `navigator.permissions`): allowed → allowed for the site, like every other prompt's Allow;
/// refused → blocked only with `remember`.
- (void)recordMediaDecision:(BOOL)allowed
                      kinds:(DewMediaKinds)kinds
                    siteURL:(const std::string&)siteURL
                    context:(CefRefPtr<CefRequestContext>)context
                   remember:(BOOL)remember
                    profile:(DewProfileKind)kind
                  profileID:(nullable NSString*)profileID;
/// `siteURL` asked for the camera / microphone or has them set in the profile: the app's settings for its site reach it.
- (void)noteMediaOrigin:(const std::string&)siteURL profile:(DewProfileKind)kind profileID:(nullable NSString*)profileID;
/// An extension uninstalled from a profile: its camera / microphone answers (Allow and Block) for its origin go with it,
/// so the same extension installed again asks again. Chrome keeps them (its uninstall clears storage and cookies only).
- (void)forgetMediaSettingsOfExtension:(NSString*)identifier profile:(DewProfileKind)kind profileID:(nullable NSString*)profileID;
/// A private page's context was released: its settings went with it.
- (void)forgetMediaOriginsOfPrivateProfile:(nullable NSString*)profileID;
/// Account switch: the media answers read for the last account's profiles go (the next account's are read when asked).
- (void)forgetMediaOrigins;
/// Account switch: the extension lists, management pages and pending extension jobs of the last account's profiles go.
- (void)forgetExtensionsOfProfiles;
/// Chromium's root with symlinks resolved (CEF compares every cache_path against it, textually).
- (NSString*)resolvedRoot;
/// The shared profile's folder (the open account's, else Chromium's global `Default`).
- (NSString*)sharedProfilePath;
/// Where the engine keeps its own files about the open account's profiles (the media answers, deleted isolated
/// profiles): its shared profile's folder, else the root; nil with account data while none is open (a switch).
- (nullable NSString*)accountFilesPath;
- (CefRefPtr<CefDictionaryValue>)makeExtraInfo;
@property(nonatomic, readonly) int scriptsVersion;
@property(nonatomic, readonly) int drmWatchVersion;
- (void)sendUserScriptsToFrame:(CefRefPtr<CefFrame>)frame;
// "High refresh rate" (patch 0027): the rate of now to a frame's renderer, while the switch is live.
- (void)sendMainFrameRateToFrame:(CefRefPtr<CefFrame>)frame;
// WebKit routing's protected playback watch of now to a frame's renderer (once it was ever on).
- (void)sendProtectedPlaybackWatchToFrame:(CefRefPtr<CefFrame>)frame;
/// Only sends if the rate has changed since launch (every renderer starts with the launch rate on its command line).
- (void)sendMainFrameRateIfChangedToFrame:(CefRefPtr<CefFrame>)frame;
/// Chrome's post-install New Tab (bubble anchor) opened within `seconds` is closed instead of adopted.
- (void)registerBrowser:(DewBrowser*)browser;
- (void)unregisterBrowser:(DewBrowser*)browser;
- (nullable DewBrowser*)browserForCefIdentifier:(int)identifier;
- (void)browserCreated:(DewBrowser*)browser;
- (NSInteger)nextHandleIdentifier;
/// NO: not ours (Chrome's default handling, e.g. a Web Store install's CRX).
- (BOOL)handleDownloadBefore:(CefRefPtr<CefBrowser>)browser
                        item:(CefRefPtr<CefDownloadItem>)item
                   suggested:(const CefString&)suggestedName
                    callback:(CefRefPtr<CefBeforeDownloadCallback>)callback;
- (void)handleDownloadUpdated:(CefRefPtr<CefBrowser>)browser
                         item:(CefRefPtr<CefDownloadItem>)item
                     callback:(CefRefPtr<CefDownloadItemCallback>)callback;
/// A CEF browser closed (`Client::OnBeforeClose`): its downloads are now read from Chrome, if it had any.
- (void)downloadPageClosed:(int)cefIdentifier;
- (void)adoptUnparentedBrowser:(CefRefPtr<CefBrowser>)browser;
/// FedCM is about to have Chromium open its IdP pop-up at `url` for `opener` (`Client::OnOpenURLFromTab`, patch 0055):
/// the next unparented browser in `opener`'s profile, within a second (and on that URL's origin once it has a URL), gets
/// `opener` as its `unparentedOpener`.
- (void)noteFedCmPopupURL:(NSURL*)url opener:(nullable DewBrowser*)opener;
/// A Chromium-made browser asked for its contents' size (`Client::OnContentsBoundsChange`): to its DewBrowser, or kept
/// for it until it's adopted (FedCM sizes its pop-up before the engine has adopted it).
- (void)contentsBoundsRequested:(NSSize)size forCefIdentifier:(int)identifier;
- (void)browserActivated:(DewBrowser*)browser;
- (void)clearBrowsingDataImpl:(DewProfileKind)kind
                    profileID:(nullable NSString*)profileID
                   completion:(void (^)(BOOL cookiesCleared))completion;
- (void)extensionsStarted;
/// Starts the hidden chrome://extensions management page and change observer on demand (e.g. when a Web Store install
/// is approved while the management page was deferred for an extension-less profile).
- (void)ensureExtensionsManagementObserver;
@property(nonatomic) BOOL allowChromeCommands;
/// Runs `block` once the profile's request context is initialized (immediately for the shared profile).
- (void)whenProfileReady:(DewProfileKind)kind profileID:(nullable NSString*)profileID run:(void (^)(void))block;
- (void)profileContextDidInitialize:(NSString*)key;
/// The shared (global) request context is initialized: profile-wide settings can be applied to it.
- (void)globalContextDidInitialize;
// Extensions in isolated profiles (DewProfileExtensions.mm).
/// Called when an isolated profile's Chromium profile finished initializing.
- (void)isolatedProfileDidInitialize:(NSString*)profileID;
/// (kind, id) of the profile a Chromium request context belongs to (Chrome-created browsers).
- (DewProfileKind)profileKindForRequestContext:(CefRefPtr<CefRequestContext>)context
                                    profileID:(NSString* _Nullable* _Nonnull)profileID;
/// Chrome-created browsers of this isolated profile are closed while its extension sync runs (welcome tabs).
- (BOOL)isIsolatedProfileSyncQuiet:(NSString*)profileID;
/// An extension opened on a private page whose workspace is on this isolated profile: its copy there is allowed in
/// incognito (Chrome reloads it), as `-allowExtensionInIncognito:` does in the shared profile; `changed` NO when there
/// was nothing to do.
- (void)allowExtensionInIncognito:(NSString*)identifier
                inIsolatedProfile:(NSString*)profileID
                       completion:(void (^)(BOOL changed))completion;
/// Web Store install approved in an isolated profile: install it into the shared profile too (queued).
- (void)mirrorWebStoreInstallToSharedProfile:(NSString*)identifier
                                    manifest:(NSString*)manifest
                                        name:(NSString*)name
                                 fromProfile:(NSString*)profileID;
/// Web Store install approved on a private page (Chrome refuses installs off the record), or an import's: the engine
/// installs it into the shared profile itself (patch 0035; queued like the syncs); `completion(installed)`.
- (void)installWebStoreExtensionInSharedProfile:(NSString*)identifier
                                       manifest:(NSString*)manifest
                                           name:(NSString*)name
                                     completion:(void (^)(BOOL installed, NSString* result))completion;
/// How an install into a profile ended (patch 0035's statuses; NotStarted: it never started, e.g. no patch).
typedef NS_ENUM(int, DewProfileInstallStatus) {
  DewProfileInstallNotStarted = 0,
  DewProfileInstallInstalled = 1,
  DewProfileInstallAlreadyInstalled = 2,
  DewProfileInstallFailed = 3,
  DewProfileInstallProfileGone = 4,
};
/// Installs the Web Store extension `identifier` into the profile, checked against `manifest` (a copy's): once, on the
/// main thread, with Chrome's words when it fails.
- (void)installFromWebStore:(NSString*)identifier
                   manifest:(NSString*)manifest
                intoProfile:(DewProfileKind)kind
                  profileID:(nullable NSString*)profileID
                 completion:(void (^)(DewProfileInstallStatus status, NSString* error))completion;
/// Loads the unpacked extension in `directory` into the profile, as "Load unpacked" does: once, with the id it gave.
- (void)loadUnpackedAt:(NSString*)directory
           intoProfile:(DewProfileKind)kind
             profileID:(nullable NSString*)profileID
            completion:(void (^)(DewProfileInstallStatus status, NSString* identifier, NSString* error))completion;
/// An import's install of `identifier` starts (`installing`) or ends: tabs Chrome opens for it meanwhile are closed unseen.
- (void)beginQuietTabsForExtensionInstall:(NSString*)identifier;
- (void)storeAnsweredQuietInstall:(NSString*)identifier mayInstall:(BOOL)mayInstall;
- (void)endQuietTabsForExtensionInstall:(NSString*)identifier installed:(BOOL)installed;
- (void)forgetQuietInstallTabs;
- (BOOL)hasQuietExtensionInstalls;
- (nullable NSString*)quietInstallOwningTabURL:(NSString*)url mayWait:(nullable BOOL*)mayWait;
// Shared-profile extension data (DewExtensions.mm).
@property(nonatomic, readonly) BOOL sharedExtensionListValid;
- (nullable NSString*)installedDirectoryOfExtension:(NSString*)identifier;
- (nullable NSString*)installLocationOfExtension:(NSString*)identifier;
- (nullable DewExtensionInfo*)extensionWithIdentifier:(NSString*)identifier;
/// `openHostedExtensionPopup:forTab:completion:` (`runAction` YES: a click) or, NO, the popup alone, as
/// chrome.action.openPopup() shows it (no activeTab). The popup is the one the action has for `tab`.
- (void)openHostedExtensionPopup:(NSString*)identifier
                          forTab:(DewBrowser*)tab
                       runAction:(BOOL)runAction
                      completion:(void (^)(DewBrowser* _Nullable popup, NSString* _Nullable error))completion;
@end

/// Key of a profile's request context: "shared", "incognito:<id>", "isolated:<id>".
NSString* DewProfileContextKey(DewProfileKind kind, NSString* _Nullable profileID);
/// `browser` belongs to that profile (kind, and the id for isolated / incognito).
BOOL DewBrowserIsInProfile(DewBrowser* browser, DewProfileKind kind, NSString* _Nullable profileID);
cef_content_setting_types_t DewCefContentSettingType(DewContentSetting setting);
cef_content_setting_values_t DewCefContentSettingValue(DewContentSettingValue value);
/// The app's rule (DewEngineCore +setAppActivationPolicyMayActivate:activate:): whether Dew may make itself active now.
BOOL DewAppMayActivate(void);
/// Brings Dew forward through the app's rules (NSApp directly before the app set them).
void DewActivateApp(void);
/// JSON string literal for `s` (for scripts).
NSString* DewJSONStringLiteral(NSString* s);
/// Whether a manifest's text is a Chrome theme, or possibly one (dew::extprompts::IsPossibleTheme): Dew installs none.
BOOL DewManifestIsPossibleTheme(NSString* _Nullable manifest);

/// Number of times a ghost window became key outside DewBrowser.activate (must stay 0).
NSInteger DewUnintendedGhostKeyCount(void);
void DewSetForeignLayoutBurstLimit(NSInteger limit);
NSInteger DewGhostWindowCount(void);
BOOL DewIsGhostWindow(NSWindow* window);
BOOL DewAnyHostWindowHoldingGhostMoves(void);

// MARK: - Browser internals

/// Internal browsers are created Alloy-style unless that failed once (then Chrome style; see DewExtensions.mm).
extern BOOL DewInternalBrowsersUseAlloy;

@class DewChromeExtensionPrompt;

@interface DewBrowser ()
// The app closed (or is closing) this browser with -close:, forced or not. Chrome still runs the page's beforeunload on
// that close (its tab close, as ⌘W in Chrome): the app asked before (Chromium patch 0087) or never asks for it (a Peek's
// or a pop-up's close, quitting, an account switch, a job's page, an agent), so its dialog is answered "leave" at once
// (`OnBeforeUnloadDialog`). Only a close the page starts itself (`window.close()`) can still ask.
@property(nonatomic, readonly) BOOL closeRequestedByApp;
// Set by DewEngineCore as it adopts the browser (`noteFedCmPopupURL:opener:`).
@property(nonatomic, readwrite, weak, nullable) DewBrowser* unparentedOpener;
// Set by DewEngineCore as it delivers a browser Chromium made during an import's install window: the
// extension it was installing, when Chromium's tag (patch 0060) is missing.
@property(nonatomic, copy, nullable) NSString* importInstallOwner;
/// Chromium asked for this adopted browser's contents size (`Client::OnContentsBoundsChange`): an adopted pop-up's
/// card takes it (FedCM's 500 pt sign-in pop-up, an extension window's `window.resizeTo`), now or once its window is
/// known, over Chrome's first layout. Ignored for any other browser (pages can't resize their tabs).
- (void)contentsBoundsRequested:(NSSize)size;
- (instancetype)initWithEngine:(DewEngineCore*)engine
                   profileKind:(DewProfileKind)kind
                     profileID:(nullable NSString*)profileID
                requestContext:(CefRefPtr<CefRequestContext>)requestContext
                        active:(BOOL)active
                      internal:(BOOL)internal;
/// Creates the Chromium browser (BrowserView + ghost CefWindow) navigating to `url`.
- (void)createWithURL:(nullable NSURL*)url extraInfo:(CefRefPtr<CefDictionaryValue>)extraInfo;
/// Holds a creation closure to invoke on the first `loadURL:` (cleared on `close:`).
- (void)setDeferredCreate:(nullable void (^)(void))create;
/// Seeds the initial ghost window size (points) before `_hostView` is attached to a pane.
- (void)setInitialSize:(NSSize)size;
- (void)setEmptySpare:(BOOL)emptySpare;
- (BOOL)needsSpeculativePreloadSync;
- (void)sendSpeculativePreloadStateToFrame:(CefRefPtr<CefFrame>)frame;
/// "Run this page without Dew"'s site of now (`runsWithoutDewSite`, "" when off) to `frame`'s renderer, or to every
/// frame's when nil: at frame creation and attach once it was ever on, and on each change.
- (void)sendRunsWithoutDewToFrame:(CefRefPtr<CefFrame>)frame;
/// A main document of `url` committed: another site's ends "Run this page without Dew".
- (void)mainDocumentCommittedForNoDew:(NSURL*)url;
/// Adopts a popup BrowserView created by Chromium (keeps window.opener).
- (void)adoptPopupBrowserView:(CefRefPtr<CefBrowserView>)browserView;
/// Adopts a browser that Chromium created in its own window (e.g. chrome.tabs.create).
- (void)adoptForeignBrowser:(CefRefPtr<CefBrowser>)browser;
/// A tab Chrome made, before the app gets it: on a New Tab page it opens about:blank, on an address that opens a stand-in
/// (`DewBlockedPages.h`) it opens that.
- (void)replaceChromeMadePage;
/// A tab Chrome made whose first page isn't decided yet (its first navigation, or before the app gets it).
- (BOOL)isChromeMadeFirstPage;
/// A tab Chrome made on a New Tab page opens about:blank in its place (`replaceChromeMadePage`, or its first navigation).
- (void)openBlankForChromeNewTabPage;
/// It did, and no main-frame navigation elsewhere has started since (an extension's `tabs.update`): a Web Store
/// install's anchor tab, dropped by that though it's about:blank by then.
- (BOOL)openedForChromeNewTabPage;
/// Turns the Chrome window that holds this browser into a ghost as soon as Chrome shows it (polling fallback).
- (void)beginForeignWindowAdoption;
/// Runs `block` once this browser's Chrome window is known, or Chrome never made one (≤ 5 s); not if it closes first.
- (void)whenForeignWindowKnown:(void (^)(void))block;
/// Its Chrome window is a popup one (`chrome.windows.create({type: 'popup'})`), not a tab's or a normal window's. Valid
/// from `whenForeignWindowKnown:`.
@property(nonatomic, readonly) BOOL foreignWindowIsPopup;
/// YES when hosted by a CefBrowserView (our own tabs and their views-hosted popups); NO for Chrome-created ones.
- (BOOL)isViewsHosted;
- (void)popupChildReady:(DewBrowser*)child;

@property(nonatomic, readonly) CefRefPtr<dew::Client> client;
@property(nonatomic, readonly) CefRefPtr<CefBrowser> cefBrowser;
@property(nonatomic, readonly) CefRefPtr<dew::BrowserViewDelegate> browserViewDelegate;
@property(nonatomic, readonly, weak) DewEngineCore* engine;
@property(nonatomic) NSInteger extensionTargetTabId;  // hosted extension popup target
/// Makes this browser's window Chrome's last-active one (extension "current window") without AppKit key changes.
- (void)makeChromeLastActive;
/// Orders the (invisible) ghost in so Chrome can show dialogs parented to it (internal browsers).
- (void)setGhostOnScreenForDialogs:(BOOL)on;
/// Tests: a drag of the file at `path` enters the page (AppKit's path, so the web contents has it as its drop data);
/// `testEndFileDrag` ends it. NO when the page has no web contents view.
- (BOOL)testDragFileOverPage:(NSString*)path;
- (void)testEndFileDrag;
/// The folder of the page's profile (its request context's cache path); nil before Chromium made the page.
@property(nonatomic, readonly, nullable) NSString* requestContextPath;
/// Chromium asks Dew to confirm an install from this page (patch 0032): the Web Store's, after the page's call went on
/// (-webStoreInstallRequested:), or a dropped .crx.
- (void)chromeAsksInstall:(DewChromeExtensionPrompt*)prompt;
@property(nonatomic, weak, nullable) DewBrowser* opener;
/// A pop-up opened by a click: its opener's page address then, for patch 0054's login pop-up rule (armed once the
/// pop-up's browser exists).
@property(nonatomic, copy, nullable) NSURL* loginPopupOpenerURL;
// Patch 0054 signals (DewThirdPartyCookies.mm), on the main thread.
- (void)onStorageAccessRefusedForSite:(NSString*)site onSite:(NSString*)topLevelSite reason:(NSInteger)reason;
- (void)onStorageAccessGrantedToSite:(NSString*)site onSite:(NSString*)topLevelSite;
/// This pop-up's click wrote that grant (its opener's page hears `onStorageAccessGrantedToSite:onSite:`).
- (void)onLoginPopupGrantedSite:(NSString*)site onSite:(NSString*)topLevelSite;

// Called by dew::Client (UI thread).
- (void)onAfterCreated:(CefRefPtr<CefBrowser>)browser;
- (BOOL)onDoClose;
- (void)onBeforeClose;
- (void)onAddressChange:(NSURL* _Nullable)url;
- (void)onTitleChange:(NSString*)title;
- (void)onFaviconURLs:(NSArray<NSURL*>*)urls;
- (void)onFullscreen:(BOOL)fullscreen;
- (void)onLoadingProgress:(double)progress;
- (void)onLoadingState:(BOOL)loading canGoBack:(BOOL)back canGoForward:(BOOL)forward;
- (void)onLoadStartMainFrame:(nullable NSURL*)documentURL;
- (void)onLoadEndMainFrame:(int)httpStatus;
- (void)onMainFrameLoadEnded:(CefRefPtr<CefFrame>)frame;
- (void)onMainFrameNavigationStarted:(NSURL*)url redirect:(BOOL)redirect post:(BOOL)post;
- (void)onLoadError:(int)code text:(NSString*)text url:(NSURL* _Nullable)url;
- (void)onMainFrameNavigationAborted:(NSURL* _Nullable)url;
- (void)onMainFrameNavigationCancelled;
- (void)onRenderProcessTerminated:(int)status;
- (void)onRenderProcessUnresponsive:(CefRefPtr<CefUnresponsiveProcessCallback>)callback;
- (void)onRenderProcessResponsive;
/// A person clicked the page or pressed a key for it (DewEngineApplication, the keyboard handler).
- (void)notePersonInput;
/// The person focused an editable field in the page or types in one: its extensions' priority lease (patch 0016).
- (void)leaseExtensionsTyping:(BOOL)typing;
- (void)onProcessMessage:(const std::string&)name args:(CefRefPtr<CefListValue>)args frame:(CefRefPtr<CefFrame>)frame;
/// Tells `frame` (each frame when nil) whether Dew shows the page, for the renderer's print hold.
- (void)sendShownStateToFrame:(CefRefPtr<CefFrame>)frame;
@property(nonatomic) int scriptsVersionAtCreate;
@property(nonatomic) int drmWatchVersionAtCreate;
- (void)noteScriptsSyncedToFrame:(CefRefPtr<CefFrame>)frame version:(int)version;
- (BOOL)needsScriptsSyncForFrame:(CefRefPtr<CefFrame>)frame version:(int)version;
- (BOOL)needsDrmWatchSyncForVersion:(int)version;
- (BOOL)needsShownSync;
- (DewOpenDecision)onBeforePopupURL:(NSURL* _Nullable)url
                       disposition:(DewDisposition)disposition
                          features:(DewPopupFeatures*)features
                       userGesture:(BOOL)gesture
                           popupId:(int)popupId
                            client:(CefRefPtr<CefClient>&)client
                         extraInfo:(CefRefPtr<CefDictionaryValue>&)extraInfo;
- (void)onBeforePopupAborted:(int)popupId;
- (BOOL)onPopupBrowserViewCreated:(CefRefPtr<CefBrowserView>)popupView isDevTools:(BOOL)devtools;
- (CefRefPtr<CefBrowserViewDelegate>)delegateForPopupWithClient:(CefRefPtr<CefClient>)client isDevTools:(BOOL)devtools;
- (BOOL)onOpenURLFromTab:(NSURL* _Nullable)url disposition:(DewDisposition)disposition userGesture:(BOOL)gesture;
- (void)onFindResult:(int)count ordinal:(int)ordinal final:(BOOL)isFinal;
- (BOOL)onKeyEvent:(NSEvent*)event pre:(BOOL)pre;
- (BOOL)onSetFocusFromSource:(int)source;
- (void)onGotFocus;
- (void)onTakeFocus:(BOOL)next;
- (BOOL)onChromeCommand:(int)commandId;
- (BOOL)onJSDialog:(DewJSDialogRequest*)request;
- (void)cancelPendingJSDialog;
- (void)onPermissionRequest:(DewPermissionRequest*)request;
- (void)onDismissPermissionPrompt:(uint64_t)promptId;
- (void)onDevToolsResult:(int)messageId success:(BOOL)success json:(const std::string&)json;
- (void)onDevToolsEvent:(const std::string&)method params:(const std::string&)params;
- (void)onRoutedDevToolsMessage:(NSData*)message root:(NSString*)root;
- (void)onMediaAccessVideo:(BOOL)video audio:(BOOL)audio;
- (NSArray<DewContextMenuAction*>*)contextActionsFor:(DewContextMenuContext*)context;
- (void)contextActionSelected:(NSString*)identifier context:(DewContextMenuContext*)context;
- (void)ghostActivationRequested;
- (void)ghostWindowCreated:(CefRefPtr<CefWindow>)window;
- (void)themeResetHostBackground;
- (void)ghostWindowDestroyed;
- (void)popupChildReady:(DewBrowser*)child;
@property(nonatomic, readonly) BOOL ignoresMouseMoves;
- (void)resignCurrent;
- (void)onStatusMessage:(NSString*)text;
- (void)onPrompt:(DewPromptRequest*)request;
- (DewNavigationPolicy)decidePolicyForURL:(NSURL*)url
                             isMainFrame:(BOOL)main
                             userGesture:(BOOL)gesture
                              isRedirect:(BOOL)redirect
                              transition:(NSString*)transition
                                  method:(NSString*)method
                                 hasBody:(BOOL)hasBody
                             backForward:(BOOL)backForward;
- (void)noteMediaGranted:(DewMediaKinds)kinds;
// Patch 0053: a screen share this page runs started, switched (`running`) or ended.
- (void)onScreenShare:(uint64_t)share
                 kind:(int)kind
        sharedBrowser:(int)shared
            canSwitch:(BOOL)canSwitch
              running:(BOOL)running;
- (void)recordContextMenuTitles:(NSArray<NSString*>*)titles;
/// Returns the command id (tag) to auto-select for a test, NSNotFound to show the menu normally.
- (NSInteger)takeContextMenuAutoSelectForTitles:(NSArray<NSString*>*)titles menu:(NSMenu*)menu;
@end

@interface DewPromptRequest ()
// Patch 0053: the engine's id for a getDisplayMedia request the app may answer with a source, and the page's hints.
- (void)setDisplayCaptureRequest:(uint64_t)request hints:(NSDictionary<NSString*, id>* _Nullable)hints;
+ (instancetype)httpAuthWithOrigin:(NSURL* _Nullable)origin
                             realm:(NSString*)realm
                           isProxy:(BOOL)isProxy
                          callback:(CefRefPtr<CefAuthCallback>)callback;
+ (instancetype)certificateErrorWithURL:(NSURL* _Nullable)url
                                   code:(NSInteger)code
                            description:(NSString*)description
                                 strict:(BOOL)strict
                      serverCertificate:(NSData* _Nullable)serverCertificate
                               callback:(CefRefPtr<CefCallback>)callback;
+ (instancetype)clientCertificateForHost:(NSString*)host
                                 isProxy:(BOOL)isProxy
                            certificates:(const std::vector<CefRefPtr<CefX509Certificate>>&)certs
                                callback:(CefRefPtr<CefSelectClientCertificateCallback>)callback;
+ (instancetype)fileChooserWithMode:(DewFileChooserMode)mode
                              title:(NSString*)title
                        defaultPath:(NSString*)defaultPath
                        acceptTypes:(NSArray<NSString*>*)types
                           callback:(CefRefPtr<CefFileDialogCallback>)callback;
+ (instancetype)externalProtocolWithURL:(NSURL*)url
                                 origin:(NSURL* _Nullable)origin
                            userGesture:(BOOL)gesture
                                handler:(void (^)(BOOL open, BOOL remember))handler;
/// `askKinds`: the kinds the person is asked for (the site already allows the rest; none: `mediaPreapproved`);
/// `siteURL`: the site of `browser`'s top-level page when it asked (`dew::MediaSiteURL`), which the answer is recorded
/// for in that browser's profile (`-[DewEngineCore recordMediaDecision:…]`).
+ (instancetype)mediaCaptureWithOrigin:(NSURL* _Nullable)origin
                                 kinds:(DewMediaKinds)kinds
                              askKinds:(DewMediaKinds)askKinds
                             requested:(uint32_t)requested
                               siteURL:(const std::string&)siteURL
                               blocked:(BOOL)blocked
                               browser:(DewBrowser*)browser
                              callback:(CefRefPtr<CefMediaAccessCallback>)callback
                               granted:(void (^)(DewMediaKinds))granted;
@end

/// Registers Dew's handler for Chrome's extension confirmations when the engine has patch 0032, and counts Chrome's
/// Views windows that could be a dialog (self-tests) (DewExtensionPrompts.mm). Called once, right after CefInitialize.
void DewInstallExtensionPromptHandler(DewEngineCore* engine);

/// Registers Dew's handler for extensions' chrome.debugger sessions when the engine has patch 0075
/// (DewExtensionDebuggers.mm). Called once, right after CefInitialize.
void DewInstallExtensionDebuggerHandler(DewEngineCore* engine);

/// A confirmation Chromium asks Dew instead of making its dialog (patch 0032, DewExtensionPrompts.mm): an install
/// ("install", or "external", "repair", "other"), a re-enable with new permissions ("reenable"), an extension's
/// permissions.request ("permissions") or a removal ("uninstall"), with what Chrome's dialog would say.
@interface DewChromeExtensionPrompt : NSObject
@property(nonatomic, readonly) int promptID;
@property(nonatomic, readonly, copy) NSString* kind;
/// The CefBrowser id of the page it's for; 0: none (an extension's worker, a removal).
@property(nonatomic, readonly) int browserID;
@property(nonatomic, readonly, copy) NSString* extensionID;
@property(nonatomic, readonly, copy) NSString* name;
/// Chrome's lines: the permissions it grants, in its words.
@property(nonatomic, readonly, copy) NSArray<NSString*>* lines;
/// A removal asked by an extension (management.uninstall, uninstallSelf); nil: by the person, from chrome://extensions.
@property(nonatomic, readonly, copy, nullable) NSString* triggeringExtensionID;
@property(nonatomic, readonly, copy, nullable) NSString* triggeringExtensionName;
@property(nonatomic, readonly, copy, nullable) NSString* profilePath;
/// Answered, or withdrawn by Chrome: nothing more to do.
@property(nonatomic, readonly) BOOL done;
/// Runs once, on a later turn of the main queue, if Chrome stops waiting before it's answered (the extension went
/// another way, its page or profile closed).
@property(nonatomic, copy, nullable) void (^withdrawnHandler)(void);
/// Chrome's answer, once: YES installs / enables / grants / removes; NO is the person's no.
- (void)answer:(BOOL)yes;
/// The page or the app went away: Chrome hears "aborted" (never a yes).
- (void)abort;
@end

/// YES when the engine has patch 0032 and Dew answers Chrome's extension confirmations itself (none of Chrome's
/// dialogs is made). Set once the handler is registered (DewInstallExtensionPromptHandler).
BOOL DewEngineAsksExtensionPrompts(void);
/// YES when the engine has patch 0032's version 2 and Dew's handler is registered: Chrome makes no window for an
/// install (none for a download's prompt, no window, New Tab page or "added" bubble after it), so there is no
/// post-install tab to drop.
BOOL DewEngineShowsNothingAfterInstalls(void);
/// Chrome Views windows made so far that could be a dialog (self-tests: none with patch 0032 during an install).
NSInteger DewViewsDialogWindowsMade(void);
/// YES once the Views window hook that counts them is installed: without it, a count of 0 means nothing.
BOOL DewViewsDialogWatcherInstalled(void);
/// Dew already decided `kind` for `extensionID` on its internal page `page` (the management page's re-enable and
/// removal): Chrome's prompt for exactly that, from that page (a removal: from its profile), is
/// answered yes at once, without asking anyone. Holds for one prompt, or until `seconds` pass.
void DewExpectChromeExtensionPrompt(DewBrowser* page, NSString* kind, NSString* _Nullable extensionID, NSTimeInterval seconds);
/// The page `cefIdentifier` closed: Chrome's prompts for it are aborted and the app's go.
void DewEndChromeExtensionPromptsOfBrowser(NSInteger cefIdentifier);
/// Dew is quitting: every prompt Chrome asked is aborted and the app's go, as Chrome's dialogs close with their browsers.
void DewEndAllChromeExtensionPrompts(void);

@interface DewExtensionInstallRequest ()
- (instancetype)initWithID:(NSString*)identifier
                      name:(NSString*)name
                      icon:(NSData* _Nullable)icon
               permissions:(NSArray<NSString*>*)permissions
                   handler:(void (^)(BOOL))handler;
@property(nonatomic, readwrite) BOOL finalConfirmation;
@property(nonatomic, readwrite) BOOL declinedTheme;
@end

// MARK: - Request objects

@interface DewPermissionRequest ()
- (instancetype)initMediaWithOrigin:(NSURL* _Nullable)origin
                              kinds:(DewPermissionKinds)kinds
                          requested:(uint32_t)requested
                           callback:(CefRefPtr<CefMediaAccessCallback>)callback;
- (instancetype)initPromptWithOrigin:(NSURL* _Nullable)origin
                               kinds:(DewPermissionKinds)kinds
                            promptId:(uint64_t)promptId
                             context:(CefRefPtr<CefRequestContext>)context
                            callback:(CefRefPtr<CefPermissionPromptCallback>)callback;
@property(nonatomic, readonly) uint64_t promptId;
- (void)dismissFromEngine;
@end

@interface DewUnresponsiveRequest ()
/// `keepWaiting` runs once; `terminate` runs once, after a wait too; nothing runs after `terminate`.
- (instancetype)initWithWait:(void (^)(void))wait terminate:(void (^)(void))terminate;
@end

@interface DewJSDialogRequest ()
- (instancetype)initWithKind:(DewJSDialogKind)kind
                      origin:(NSURL* _Nullable)origin
                     message:(NSString*)message
               defaultPrompt:(NSString*)defaultPrompt
                    isReload:(BOOL)isReload
                    callback:(CefRefPtr<CefJSDialogCallback>)callback;
- (void)cancelFromEngine;
- (void)dismissFromEngine;
@end

typedef NS_ENUM(NSInteger, DewDownloadRefresh) { DewDownloadRefreshUnchanged, DewDownloadRefreshChanged, DewDownloadRefreshGone };

@interface DewDownload ()
- (instancetype)initWithIdentifier:(uint32_t)identifier;
- (void)updateFromItem:(CefRefPtr<CefDownloadItem>)item;
- (void)setSuggestedName:(NSString*)name;
@property(nonatomic) CefRefPtr<CefDownloadItemCallback> itemCallback;
@property(nonatomic, readwrite) NSInteger browserIdentifier;
/// Started by an off-the-record browser (a private page's), or by none the engine could tell: the log never names its
/// file or folder (`dew::IsOffTheRecord`).
@property(nonatomic) BOOL offTheRecord;
@property(nonatomic, readwrite, copy, nullable) NSURL* destination;
/// Reads the danger state through patch 0007's exports (in-progress downloads only).
- (void)refreshDanger;
/// Reads state, progress and danger through patch 0007 without the page that started the download (CEF stops
/// reporting once it closes). Gone: no loaded profile has it any more; it's then reported canceled.
- (DewDownloadRefresh)refreshFromChrome;
/// Waiting for the app to choose a folder ("Ask me first"): not reported to the delegate yet.
@property(nonatomic) BOOL awaitingDestination;
/// The page that started it has closed (`Client::OnBeforeClose`): CEF reports nothing more about it, so the engine
/// reads it from Chrome (-[DewEngineCore watchOrphanedDownloads]).
@property(nonatomic) BOOL pageClosed;
@end
