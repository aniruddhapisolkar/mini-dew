// Chromium engine lifecycle (CefInitialize / message pump / profiles / downloads / extensions).
// Must not include C++ or CEF headers (imported by Swift).
#import <Cocoa/Cocoa.h>
#import <UserNotifications/UserNotifications.h>
#import <DewEngine/DewBrowser.h>
#import <DewEngine/DewTypes.h>

NS_ASSUME_NONNULL_BEGIN

@class DewEngineCore;

/// An extension's `chrome.debugger` session (Chromium patch 0075): which extension, and the page it's on.
@interface DewExtensionDebuggerSession : NSObject
@property(nonatomic, readonly) NSInteger sessionID;
@property(nonatomic, readonly, copy) NSString* extensionID;
/// The extension's name, as its manifest gives it.
@property(nonatomic, readonly, copy) NSString* name;
/// The CefBrowser id of the page the session is on; 0: none (a worker, the extension's own background page).
@property(nonatomic, readonly) NSInteger browserIdentifier;
/// The target's DevTools type: "page", "iframe", "worker", "service_worker", "background_page", "other".
@property(nonatomic, readonly, copy) NSString* targetKind;
- (instancetype)initWithID:(NSInteger)sessionID
               extensionID:(NSString*)extensionID
                      name:(NSString*)name
                   browser:(NSInteger)browserIdentifier
                targetKind:(NSString*)targetKind NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

typedef NS_ENUM(NSInteger, DewWebsiteDataClearResult) {
  DewWebsiteDataClearResultCleared,
  DewWebsiteDataClearResultPartial,
  DewWebsiteDataClearResultFailed,
};

NS_SWIFT_UI_ACTOR
@protocol DewEngineDelegate <NSObject>
- (nullable NSURL*)engine:(DewEngineCore*)engine destinationForSuggestedFilename:(NSString*)filename mimeType:(NSString*)mimeType;
- (void)engine:(DewEngineCore*)engine didStartDownload:(DewDownload*)download;
- (void)engine:(DewEngineCore*)engine downloadDidUpdate:(DewDownload*)download;
- (void)engine:(DewEngineCore*)engine didCreateUnparentedBrowser:(DewBrowser*)browser disposition:(DewDisposition)disposition;
- (void)engineExtensionsDidChange:(DewEngineCore*)engine;
- (void)engine:(DewEngineCore*)engine extensionInstallRequest:(DewExtensionInstallRequest*)request;
@optional
/// An extension asks for its side panel on `tab` (Chromium patch 0014; Chrome's own side panel never shows): `request` 0
/// toggles it (a click on its action with openPanelOnActionClick), 1 opens it (`sidePanel.open()`), 2 closes it
/// (`sidePanel.close()`); `scope` 0 = the panel the page's options give, 1 = the page's own panel, 2 = the extension's
/// default (window) panel.
- (void)engine:(DewEngineCore*)engine
    extensionSidePanelRequest:(NSInteger)request
                    extension:(NSString*)identifier
                       forTab:(DewBrowser*)tab
                        scope:(NSInteger)scope;
/// An extension changed its side panel options (`sidePanel.setOptions()`): for `tab`, or nil for its default options
/// (or a page the engine doesn't know).
- (void)engine:(DewEngineCore*)engine extensionSidePanelOptionsDidChange:(NSString*)identifier forTab:(nullable DewBrowser*)tab;
/// "Ask me first" downloads: return YES to choose the folder asynchronously and call `completion` with it (the engine
/// saves under a de-duplicated "name (n).ext" there) or nil to cancel the download. NO: the synchronous destination.
- (BOOL)engine:(DewEngineCore*)engine
    chooseDestinationForSuggestedFilename:(NSString*)filename
                                 mimeType:(NSString*)mimeType
                               completion:(void (^)(NSURL* _Nullable directory))completion;
/// Whether the page that started a download never downloads (one of the app's hidden pages, such as Magic Previews'):
/// asked before anything else about it, the folder question included. YES cancels it there.
- (BOOL)engine:(DewEngineCore*)engine refusesDownloadFromBrowser:(NSInteger)browserIdentifier;
/// An extension asked for something Chrome confirms with a dialog of its own (permissions.request, uninstallSelf): the
/// app asks the user and answers `prompt`. Unimplemented: Chrome's dialog stays as Chrome leaves it.
- (void)engine:(DewEngineCore*)engine extensionPrompt:(DewExtensionPrompt*)prompt;
/// An isolated profile (workspace with separate cookies) finished loading: its extensions can be synced.
- (void)engine:(DewEngineCore*)engine isolatedProfileDidLoad:(NSString*)profileID;
/// An isolated profile's extensions changed without a sync (a page's own Web Store install there, mirrored into the
/// shared profile): its next sync runs even when it asks for what the last one did.
- (void)engine:(DewEngineCore*)engine isolatedProfileExtensionsChangedByPage:(NSString*)profileID;
/// An extension's action state changed (setIcon, setBadgeText, …; a page's own values are cleared when it navigates):
/// on the page `browserIdentifier`, or 0 for its default (every page without a value of its own). Coalesced per run
/// loop turn. Only with Chromium patch 0013 (`extensionActionChangesSupported`).
- (void)engine:(DewEngineCore*)engine extensionActionDidChange:(NSString*)extensionID browser:(NSInteger)browserIdentifier;
/// An extension asks to show its popup over `tab` (`chrome.action.openPopup()`, Chromium patch 0017): `tab` is the page
/// in front of the window Chrome takes as current. Return NO to refuse (the call fails, as Chrome's does for a window
/// that isn't in front). YES: call `open` once, later; it opens the popup page as `openHostedExtensionPopup` does,
/// without running the action (no activeTab), and passes it (or nil and an error) to its completion.
/// The extensions holding Chrome's password saving off (`passwordSavingControllers`) changed.
- (void)engine:(DewEngineCore*)engine passwordSavingControllersDidChange:(NSSet<NSString*>*)extensionIDs;
/// An extension attached `chrome.debugger` to a target (Chromium patch 0075), whatever Chrome's silent switch says.
/// Asked on the main thread inside Chrome's attach: answer at once. NO refuses it (the extension's attach fails as for a
/// target it can't attach to). Unimplemented: every session goes ahead, untold.
- (BOOL)engine:(DewEngineCore*)engine extensionDebuggerAttached:(DewExtensionDebuggerSession*)session;
/// A session told to `engine:extensionDebuggerAttached:` ended, whichever way it went (the extension's detach, its page
/// or the extension going, `detachExtensionDebugger:`). On a later turn of the main queue.
- (void)engine:(DewEngineCore*)engine extensionDebuggerDetached:(NSInteger)sessionID;
- (BOOL)engine:(DewEngineCore*)engine
    extensionPopupRequest:(NSString*)identifier
                   forTab:(DewBrowser*)tab
                     open:(void (^)(void (^completion)(DewBrowser* _Nullable popup, NSString* _Nullable error)))open;
@end

NS_SWIFT_UI_ACTOR
@interface DewEngineSettings : NSObject
@property(nonatomic, copy) NSURL* userDataDirectory;
/// Each account's data of its own: the open account's name for its profiles. Its shared
/// profile is `userDataDirectory/<accountProfile>` (not Chromium's global one) and its isolated ones
/// `userDataDirectory/<accountProfile>.Isolated-…`: Chromium only makes profiles directly in its root. Nil: the shared
/// profile is Chromium's global one (`Default`) and the isolated ones `Isolated-…`.
@property(nonatomic, copy, nullable) NSString* accountProfile;
@property(nonatomic) BOOL useMockKeychain;
/// The Keychain item (service, account) Chromium keeps its data key's password in (CEF's `keychain_service_name` and
/// `keychain_account_name`). Nil: Chromium's default ("Chromium Safe Storage", "Chromium").
@property(nonatomic, copy, nullable) NSString* keychainServiceName;
@property(nonatomic, copy, nullable) NSString* keychainAccountName;
@property(nonatomic) BOOL inProcessGPU;
/// 0 = no TCP debugging port (default; tests only).
@property(nonatomic) NSInteger remoteDebuggingPort;
@property(nonatomic, copy) NSArray<NSURL*>* unpackedExtensions;
/// Extra Chromium switches. Empty string value == switch without value.
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* extraSwitches;
/// Run helpers in Chromium's seatbelt sandbox (default YES).
@property(nonatomic) BOOL sandboxed;
/// Browser-level DevTools over an in-process pipe (no TCP port). Needed for extension management
/// (Extensions.* domain). Default NO (breaks the network service with the codec CEF build).
@property(nonatomic) BOOL browserPipe;
/// Create a Chrome toolbar (location bar only) in every ghost window so native extension action
/// popups can anchor. Default NO (no toolbar: native popups are disabled).
@property(nonatomic) BOOL chromeToolbar;
/// Called on the main thread once the CEF framework is loaded (here, or earlier when `chromiumMajorVersion` was asked
/// first, as the newer-engine guard does), before CefInitialize (not when the load fails).
/// The load makes PartitionAlloc's malloc zone the process's default zone (the framework's static initializer): work on
/// other threads that allocates with `malloc` must not straddle that switch (`LaunchPrefetch`), so it starts here. Any
/// SQLite work (SQLCipher or the system's libsqlite3) on another thread before this point can spin forever: SQLite asks
/// the default zone for a block's size, and PartitionAlloc's zone answers 0 for a block the system's zone made.
@property(nonatomic, copy, nullable) void (^frameworkLoaded)(void);
/// "High refresh rate" switches live (Chromium patch 0027): on an engine that exports `dew_main_frame_full_rate_v1`,
/// every renderer starts with `ThrottleMainFrameTo60Hz` (the engine adds it) and `mainFrameFullRate` lifts it for the
/// renderer (`-setMainFrameFullRate:` later). Without the export it does nothing: `extraSwitches` decide, at launch.
@property(nonatomic) BOOL liveMainFrameRate;
/// Pages draw at the display's rate from the start (with `liveMainFrameRate` on an engine with patch 0027).
@property(nonatomic) BOOL mainFrameFullRate;
/// This launch shows sites' notifications through macOS (not Chromium's own pop-ups): the app's notification center
/// delegate. On an engine with patch 0038 (export `dew_mac_notifications_un_v1`), Chromium posts sites' banners
/// through UNUserNotificationCenter, and this delegate becomes the center's before CefInitialize: Chromium hands it its
/// own delegate (`-dew_addChromiumNotificationDelegate:`), and it passes on the responses for Chromium's
/// notifications. Without the export nothing is set.
@property(nonatomic, strong, nullable) id<UNUserNotificationCenterDelegate> notificationCenterDelegate;
/// The app keeps its own passkeys (Chromium patch 0067): Chromium's WebAuthn calls go to `DewPasskeyStore`'s handler and
/// passkey autofill to the page's delegate. Without the patch's exports nothing changes.
@property(nonatomic) BOOL passkeyStore;
/// Defer starting the external CEF message pump (`dew::PumpSetRunning(true)`) until `-startMessagePump` is called
/// after the first window is ordered on screen so Chromium UI tasks do not compete with pre-first-frame SwiftUI layout.
@property(nonatomic) BOOL deferMessagePumpStart;
@end

NS_SWIFT_UI_ACTOR
@interface DewEngineCore : NSObject

/// Initializes Chromium. Must be called on the main thread before `-[NSApplication run]`.
/// Returns nil on failure; `*exitCode` receives CefGetExitCode() (e.g. another instance owns the profile).
+ (nullable DewEngineCore*)startWithSettings:(DewEngineSettings*)settings exitCode:(int*)exitCode;
+ (nullable DewEngineCore*)sharedIfStarted;
/// Starts the external CEF message pump when deferred via `DewEngineSettings.deferMessagePumpStart` (idempotent).
- (void)startMessagePump;
/// Runs a brief bounded slice (<= 10 ms) of the external CEF message pump during cold launch so initial browser
/// creation flushes renderer spawn and navigation IPCs before SwiftUI window construction runs.
- (void)pumpLaunchWork;
/// Same as `-pumpLaunchWork`, with an explicit millisecond budget.
- (void)pumpLaunchWorkWithBudgetMs:(double)maxMs;
/// Pumps the engine's UI thread for at most `maxMs` until the open account's async Chromium profile context has
/// initialized so cold-launch early browser creation executes synchronously instead of queuing behind shell init.
- (BOOL)pumpUntilAccountProfileReadyWithBudgetMs:(double)maxMs;
/// "High refresh rate" (Chromium patch 0027, `DewEngineSettings.liveMainFrameRate`): pages' main frames at the display's
/// rate (YES) or held to 60 Hz (NO) in every renderer, open pages included, from their next frame; renderers started
/// later start that way. NO when the switch isn't live (no `liveMainFrameRate`, or an engine without the export): the
/// rate chosen at launch holds until a restart.
- (BOOL)setMainFrameFullRate:(BOOL)fullRate;
/// The switch above is live (it was asked for, and the engine has patch 0027).
@property(nonatomic, readonly) BOOL mainFrameRateIsLive;
/// Times a ghost window became key outside -[DewBrowser activate] (must stay 0).
+ (NSInteger)unintendedGhostKeyCount;
/// YES for the engine's hidden ghost windows (never meant to be key or visible).
+ (BOOL)isGhostWindow:(NSWindow*)window;
/// YES when the engine has patch 0032: Chrome asks Dew to confirm extension installs, re-enables, permission requests
/// and removals, and makes none of its dialogs for them.
+ (BOOL)asksExtensionPrompts;
/// YES when the engine has patch 0032's version 2: Chrome also makes no window for an install (none for the prompt of a
/// store download whose page went; no window, New Tab page or "added" bubble after it).
+ (BOOL)showsNothingAfterInstalls;
/// Browsers Chrome made on its own that the engine adopted so far (tabs, windows; closed at once or delivered).
+ (NSInteger)unparentedBrowsersAdopted;
/// Chrome Views windows made so far that could be a dialog (self-tests: none during an install with patch 0032).
+ (NSInteger)viewsDialogWindowsMade;
/// YES once the hook that counts them is installed: without it, a count of 0 means nothing.
+ (BOOL)viewsDialogWatcherInstalled;
/// The Chrome Web Store script that shows "Add to Dew" for "Add to Chrome" (tests run it on a fixture page).
+ (NSString*)webStoreLabelScript;
/// Corners of Chrome's video Picture-in-Picture window, for the ones opened afterwards (default 10 pt, continuous).
+ (void)setPictureInPictureCornerRadius:(CGFloat)radius continuous:(BOOL)continuous;
/// The video Picture-in-Picture window's own minimize and close ask `handler` first (Chromium patch 0094): it gets whether
/// the video pauses (close) and a block that closes the window, and answers whether it took the close (then it calls the
/// block, once). Back to tab isn't asked. NO: the engine has no such hook, and the window closes as before. nil removes it.
+ (BOOL)setPictureInPictureCloseHandler:(BOOL (^_Nullable)(BOOL pause, dispatch_block_t close))handler;
/// The app's activation rules (AppActivation). `mayActivate`: whether Dew may make itself the active app now; while it
/// says no, or Dew isn't the active app, Chromium's windows never activate the app themselves. `activate`: brings
/// Dew forward for the engine (a second launch on the profile), through those rules. Before both are set: Chromium's
/// own behavior, and NSApp directly.
+ (void)setAppActivationPolicyMayActivate:(BOOL (^)(void))mayActivate activate:(void (^)(void))activate;
/// Tests: dew-engine.log rotates past `bytes` (0: the default, 10 MB); `line` is written to it.
+ (void)setLogSizeLimitForTesting:(NSInteger)bytes;
/// Tests: how many layout changes of an adopted Chrome window are followed per second (10).
+ (void)setForeignLayoutBurstLimitForTesting:(NSInteger)limit;
+ (void)logLineForTesting:(NSString*)line;
/// Writes `line` to dew-engine.log (no page addresses or titles in it).
+ (void)logLine:(NSString*)line;
/// YES when this engine posts sites' banners through UNUserNotificationCenter (patch 0038) and the app's notification
/// center delegate was installed for it (`DewEngineSettings.notificationCenterDelegate`).
+ (BOOL)siteNotificationsUseUserNotifications;
/// Tests: `address` as dew-engine.log writes it, in a published (`fullAddress` NO) or development build's form.
+ (NSString*)logAddressForTesting:(NSString*)address offTheRecord:(BOOL)offTheRecord fullAddress:(BOOL)fullAddress;
/// Tests: a download's file `path` as dew-engine.log writes it.
+ (NSString*)logFileForTesting:(NSString*)path offTheRecord:(BOOL)offTheRecord fullPath:(BOOL)fullPath;
/// This build's log keeps whole page addresses (a development build).
+ (BOOL)logKeepsFullAddresses;
/// The Chromium version of the CEF framework this app loads (`cef_version_info`, read from the framework itself, not
/// from the headers Dew was compiled against): its major (156) and the whole of it ("156.0.8078.80"). Known before the
/// engine starts: asking loads the framework early (main thread), which starting would do anyway. 0 and "" when the
/// framework can't be loaded. For the newer-engine data guard (`EngineDataMarker`).
@property(class, nonatomic, readonly) NSInteger chromiumMajorVersion;
@property(class, nonatomic, readonly, copy) NSString* chromiumVersion;
/// Dew's passkey gate is enforced inside Blink (patch 0049) in this launch's renderers: process-wide, so a page that runs
/// without Dew's scripts (developer mode) still has it.
@property(class, nonatomic, readonly) BOOL nativePasskeyGateActive;

- (instancetype)init NS_UNAVAILABLE;

@property(nonatomic, weak, nullable) id<DewEngineDelegate> delegate;
@property(nonatomic, readonly, copy) NSString* versionDescription;
@property(nonatomic, readonly) BOOL isShutDown;
@property(nonatomic, readonly, copy) NSURL* userDataDirectory;
/// The open account's profiles (`DewEngineSettings.accountProfile`); nil without account data.
@property(nonatomic, readonly, copy, nullable) NSString* accountProfile;

/// Another account's data, in the same process (`DewEngineSettings.accountProfile` must have been set): every browser
/// closes, internal ones too, the profiles in use flush their cookies and are let go, and from then on the shared and
/// isolated profiles are `name`'s. A browser asked for meanwhile is closed at once, and a tab Chrome opens later in a
/// profile let go (an extension's) is closed, never shown. `completion` once the old browsers are gone.
- (void)switchToAccountProfile:(NSString*)name completion:(void (^)(void))completion;
/// The first half of a switch: every browser closes and the open account's profiles are let go; nothing is made until
/// `openAccountProfile:` (the app chooses the next account's folder in between, with nothing of the last one open).
- (void)closeAccountProfileWithCompletion:(void (^)(void))completion;
/// The second half: `name`'s profiles are the shared and isolated ones from now on.
- (void)openAccountProfile:(NSString*)name;

/// `afterCommit`: the Chromium browser is made in the turn after the first commit with the returned browser's view in a
/// window (at the latest 0.25 s after the ask), not at once; its view, background and `loadURL:` work at once (a load waits).
- (DewBrowser*)createBrowserWithURL:(nullable NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(nullable NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit;

/// `deferUntilLoad`: when `url` is nil, hold off creating the Chromium browser until the caller invokes `loadURL:`
/// (after attaching its delegate), so the initial navigation goes straight to the target URL without an intermediate
/// `about:blank` load or pre-delegate callbacks.
/// `initialSize`: preferred initial viewport size (points) used before the host view is attached to a pane.
- (DewBrowser*)createBrowserWithURL:(nullable NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(nullable NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit
                    deferUntilLoad:(BOOL)deferUntilLoad;

- (DewBrowser*)createBrowserWithURL:(nullable NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(nullable NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit
                    deferUntilLoad:(BOOL)deferUntilLoad
                       initialSize:(NSSize)initialSize;

- (DewBrowser*)createBrowserWithURL:(nullable NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(nullable NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit
                    deferUntilLoad:(BOOL)deferUntilLoad
                       initialSize:(NSSize)initialSize
                        emptySpare:(BOOL)emptySpare;

- (void)setUserScripts:(NSArray<DewUserScript*>*)scripts;

- (void)clearWebsiteDataForProfile:(DewProfileKind)kind
                         profileID:(nullable NSString*)profileID
                        completion:(void (^)(DewWebsiteDataClearResult result))completion;
/// The engine has pending patch 0024: certificate errors on hosts that only allow secure connections can't be
/// continued past, and `hstsActiveForHost` answers.
+ (BOOL)strictCertificateErrorsSupported;
/// The engine has pending patch 0053 and it's on: screen shares are answered with the source the app picks (a page, or a
/// window or a screen in macOS's picker).
+ (BOOL)screenSharePickerSupported;
/// Whether `host` only allows secure connections in the profile (HSTS: Chromium's preload list and what sites asked
/// for there; for a private profile or one not loaded, the preload list only). NO when the engine can't say (an
/// engine without 0024).
- (void)hstsActiveForHost:(NSString*)host
                  profile:(DewProfileKind)kind
                profileID:(nullable NSString*)profileID
               completion:(void (^)(BOOL active))completion;
- (void)clearCookiesForProfile:(DewProfileKind)kind
                     profileID:(nullable NSString*)profileID
                    completion:(void (^)(BOOL cleared))completion;
- (void)setCookies:(NSArray<NSHTTPCookie*>*)cookies
           profile:(DewProfileKind)kind
         profileID:(nullable NSString*)profileID
        completion:(void (^)(NSInteger imported))completion;
/// Stores cookies (host-only vs domain, path, Secure, HttpOnly, SameSite, expiry, priority; CEF drops creation /
/// last-access time). `completion` receives how many Chromium accepted.
- (void)importCookies:(NSArray<DewCookie*>*)cookies
              profile:(DewProfileKind)kind
            profileID:(nullable NSString*)profileID
           completion:(void (^)(NSInteger stored))completion NS_SWIFT_NAME(importCookies(_:profile:profileID:completion:));
/// Every cookie of a profile (CefCookieManager::VisitAllCookies; expired ones are not reported). Partitioned (CHIPS)
/// cookies are included without their partition key: CefCookie has no such field.
- (void)allCookiesForProfile:(DewProfileKind)kind
                   profileID:(nullable NSString*)profileID
                  completion:(void (^)(NSArray<DewCookie*>* cookies))completion;
/// The native inventory of stored website data, keyed by site. Nil if the engine or profile cannot list it.
- (void)websiteDataForProfile:(DewProfileKind)kind
                    profileID:(nullable NSString*)profileID
                   completion:(void (^)(NSString* _Nullable json))completion NS_SWIFT_NAME(websiteData(profile:profileID:completion:));
/// Deletes cookies and store data of the selected site keys. Without native filtering, reports partial coverage.
- (void)deleteWebsiteDataForSites:(NSArray<NSString*>*)sites
                          profile:(DewProfileKind)kind
                        profileID:(nullable NSString*)profileID
                       completion:(void (^)(DewWebsiteDataClearResult result))completion;
/// Writes a profile's pending cookie changes to disk (CefCookieManager::FlushStore).
- (void)flushCookiesForProfile:(DewProfileKind)kind profileID:(nullable NSString*)profileID completion:(void (^)(void))completion;
- (void)cookiesForURL:(NSURL*)url
              profile:(DewProfileKind)kind
            profileID:(nullable NSString*)profileID
           completion:(void (^)(NSArray<NSHTTPCookie*>* cookies))completion;

- (void)setContentSetting:(DewContentSetting)setting
                   origin:(NSURL*)origin
                    value:(DewContentSettingValue)value
                  profile:(DewProfileKind)kind
                profileID:(nullable NSString*)profileID;
/// Back to the default where the setting is still `current` (a removed site row's own value, not a prompt's answer
/// given since); camera / microphone also for the origins of that site a prompt was answered for.
- (void)clearContentSetting:(DewContentSetting)setting
                     origin:(NSURL*)origin
                ifCurrently:(DewContentSettingValue)current
                    profile:(DewProfileKind)kind
                  profileID:(nullable NSString*)profileID;
/// This origin only (not the other origins of its site), and only when what applies there differs: the app's settings
/// brought to an origin as it asks, not an edit (pending answers stay valid).
- (void)reconcileContentSetting:(DewContentSetting)setting
                         origin:(NSURL*)origin
                          value:(DewContentSettingValue)value
                        profile:(DewProfileKind)kind
                      profileID:(nullable NSString*)profileID;
/// What applies to `origin` now (its own setting, else the profile's default); Default when the profile isn't loaded.
- (DewContentSettingValue)contentSetting:(DewContentSetting)setting
                                 origin:(NSURL*)origin
                                profile:(DewProfileKind)kind
                              profileID:(nullable NSString*)profileID;
/// Camera / microphone `origin` has for this visit only (Chromium patch 0033): `contentSetting` reads it as Allow, but
/// nothing keeps it. NO for other settings, without the patch, or with no page open in the profile.
- (BOOL)contentSettingIsAllowedOnce:(DewContentSetting)setting
                             origin:(NSURL*)origin
                            profile:(DewProfileKind)kind
                          profileID:(nullable NSString*)profileID;
/// The origins in the profile that asked for the camera / microphone or had either set (kept across launches for a
/// persistent profile): where a kept answer may be.
- (NSArray<NSURL*>*)mediaOriginURLsForProfile:(DewProfileKind)kind profileID:(nullable NSString*)profileID
    NS_SWIFT_NAME(mediaOriginURLs(for:profileID:));
/// Runs `block` (on the main thread) once the profile has loaded: at once when it has. Nothing without an open account.
- (void)whenProfileReady:(DewProfileKind)kind profileID:(nullable NSString*)profileID run:(void (^)(void))block
    NS_SWIFT_NAME(whenProfileReady(_:profileID:run:));
- (void)deleteProfileData:(DewProfileKind)kind profileID:(nullable NSString*)profileID completion:(void (^)(void))completion;

// MARK: Profile-wide settings (applied to every profile, now and when one is created)
/// Chrome's "Block third-party cookies" (`profile.cookie_controls_mode`); NO blocks them.
- (void)setThirdPartyCookiesAllowed:(BOOL)allowed;
/// FedCM is on: the framework has Chromium patch 0055 and DEW_ENGINE_NO_FEDCM isn't set.
@property(nonatomic, readonly) BOOL fedcmEnabled;
/// FedCM's bubble shows whole in a page narrower than it, overhanging the page's edge if need be, instead of hiding
/// (Chromium patch 0059, after 0055). NO without it: a side page at its usual width never shows the chooser.
@property(class, nonatomic, readonly) BOOL fedcmShowsInNarrowPages;
/// Docked DevTools' ⌘C ⌘V ⌘X ⌘A ⌘Z and Dew's ⌘ shortcuts reach the page's key handler, and its right-click menu opens
/// (the update of Chromium patch 0057). NO without it: in docked DevTools those keys and right-click do nothing.
@property(class, nonatomic, readonly) BOOL devToolsDockedKeysAndMenu;
/// A tab Chrome makes itself (an extension's `chrome.tabs.create`) after an in-place account switch opens in the new
/// account's profile (Chromium patch 0063, after 0048). NO without it: such a tab crashes the app.
@property(class, nonatomic, readonly) BOOL chromeMadeTabsSurviveAccountSwitch;
/// A page can keep its DevTools in a window of its own, never docked (`DewBrowser.setDevToolsInOwnWindow:`; the pending
/// update of Chromium patch 0057). NO without it: a sign-in pop-up's page has no DevTools.
@property(class, nonatomic, readonly) BOOL devToolsInOwnWindowSupported;
/// A site's Auto-Play setting reaches its pages (Chromium patch 0073): AUTOPLAY BLOCK lets nothing autoplay, ASK only
/// muted media ("Silent only"), until the person interacts with the page. NO without it: Chromium never reads AUTOPLAY,
/// so every site autoplays, and ASK isn't a value it keeps for it.
@property(class, nonatomic, readonly) BOOL autoplaySitePolicySupported;
/// WebKit routing's protected playback watch: the renderer's media observer installs its EME hooks only with it (new
/// pages get it in their `extra_info` "drmWatch", live ones and their documents by "dew.drmwatch"); turned off, the
/// hooks report nothing. Off by default.
@property(nonatomic) BOOL protectedPlaybackWatch;
/// Page appearance for every existing and future profile, including incognito.
- (void)setColorScheme:(DewColorScheme)scheme;
/// Default value of a content setting for every site in every non-incognito profile (per-site settings keep
/// precedence); `DewContentSettingValueDefault` restores Chromium's own default.
- (void)setDefaultContentSetting:(DewContentSetting)setting value:(DewContentSettingValue)value;

/// Closes all browsers, flushes storage and calls CefShutdown (blocking, pumps CEF). Safe to call more than once.
- (void)shutdown;
/// Non-blocking shutdown: closes browsers while the run loop keeps pumping, then calls CefShutdown.
- (void)shutdownWithCompletion:(void (^)(void))completion;
/// Startup self-check of the private Chromium view classes it depends on (empty == OK).
@property(nonatomic, readonly, copy) NSArray<NSString*>* selfCheckFailures;
/// A page's synthetic activation is running while one of Dew's text fields has the keys: Chromium's focus restore for it
/// asks the window to give the page the keys, which would end the field's editing. The window refuses it while this is YES.
@property(nonatomic, readonly) BOOL holdsPageFocus;
/// Hidden pages can be freed in place, keeping their history (Chromium patch 0009 with WebContentsDiscard on).
@property(nonatomic, readonly) BOOL canDiscardPages;
/// Pages can draw <select> and other popups themselves instead of a native menu (Chromium patch 0011).
@property(nonatomic, readonly) BOOL canKeepPopupsInPage;
/// Extensions allowed in incognito see private pages through Chrome's tabs and windows APIs (Chromium patch 0052).
@property(nonatomic, readonly) BOOL extensionsSeePrivatePages;
/// Pages give Chromium's Annotated Page Content (Chromium patch 0012, `-[DewBrowser pageContentWithFlags:completion:]`).
@property(nonatomic, readonly) BOOL canReadPageContent;

// MARK: Browser-level DevTools (in-process pipe)
@property(nonatomic, readonly) BOOL hasBrowserPipe;
- (void)browserDevToolsMethod:(NSString*)method
                   paramsJSON:(nullable NSString*)paramsJSON
                    sessionID:(nullable NSString*)sessionID
                   completion:(void (^)(NSString* _Nullable resultJSON, NSString* _Nullable error))completion;

// MARK: Extensions
@property(nonatomic, readonly, copy) NSArray<DewExtensionInfo*>* installedExtensions;
/// The last listing succeeded (`installedExtensions` is Chrome's list, not empty for want of one).
@property(nonatomic, readonly) BOOL installedExtensionsListed;
/// The extensions that turned Chrome's password saving off (`chrome.privacy.services.passwordSavingEnabled` set to
/// false) and hold it so, in any loaded profile but a private page's: the shared profile, an account's, a separate-cookies
/// workspace's. Changes reach the delegate (`engine:passwordSavingControllersDidChange:`).
@property(nonatomic, readonly) NSSet<NSString*>* passwordSavingControllers;
/// Tests: the extension holding Chrome's password saving off in one loaded profile, nil if none (or not loaded).
- (nullable NSString*)passwordSavingControllerForProfile:(DewProfileKind)kind profileID:(nullable NSString*)profileID;
/// Starts the (lazy) extension management page and publishes the installed list (engineExtensionsDidChange).
- (void)warmUpExtensions;
- (void)refreshExtensionsWithCompletion:(void (^)(void))completion;
- (void)setExtension:(NSString*)identifier enabled:(BOOL)enabled completion:(void (^)(NSString* _Nullable error))completion;
- (void)uninstallExtension:(NSString*)identifier completion:(void (^)(NSString* _Nullable error))completion;
/// Turns an extension Chrome disabled for new permissions (`needsPermissionApproval`) back on, granting them: Chrome's
/// own re-enable path, its confirmation answered by the engine (the user answered Dew's prompt). `setExtension:enabled:`
/// refuses to enable such an extension. `version`: the version whose permissions the user saw; refused ("version changed")
/// when the extension is another by now, so an update under the prompt is never granted unseen. nil: the listed one.
- (void)acceptNewPermissionsOfExtension:(NSString*)identifier
                                version:(nullable NSString*)version
                             completion:(void (^)(NSString* _Nullable error))completion;
- (void)loadUnpackedExtensionAtPath:(NSString*)path completion:(void (^)(NSString* _Nullable identifier, NSString* _Nullable error))completion;
- (nullable DewExtensionActionState*)actionStateForExtension:(NSString*)identifier tab:(DewBrowser*)tab;
/// The key bindings of `tab`'s profile as Chrome has them now (its `extensions.commands` preference, which holds every
/// extension command's key: the manifest's suggested key Chrome assigned at install, or the one set at
/// chrome://extensions/shortcuts): each `{key: "mac:Command+Shift+X", extension: <id>, command: <name>}`. Empty when the
/// page is closed or the profile has none.
- (NSArray<NSDictionary<NSString*, NSString*>*>*)extensionKeyBindingsForTab:(DewBrowser*)tab;
/// Goes up on every change to those key bindings in any loaded profile (and when a profile loads), at the change: what
/// was read before is current while it's unchanged.
@property(nonatomic, readonly) NSUInteger extensionKeyBindingsRevision;
/// The engine reads extensions' live action state and reports its changes (Chromium patch 0013). NO: the action state is
/// the manifest's title and icon, with no badge.
@property(nonatomic, readonly) BOOL extensionActionChangesSupported;
/// Pages watched and changes reported so far (tests).
@property(nonatomic, readonly, copy) NSString* extensionActionDiagnostics;
/// A click on the extension's action for `tab`. With Chromium patch 0017 it runs as Chrome's toolbar runs it: the
/// extension gets activeTab on the page, then either its popup opens in a new browser handle whose chrome.tabs/windows
/// APIs resolve to `tab` (the popup URL the action has for that page), or the action ran without one
/// (`action.onClicked`, or actions the extension was blocked from running there): completion(nil, nil). Without the
/// patch only the manifest's popup opens; a popup-less action fails.
- (void)openHostedExtensionPopup:(NSString*)identifier
                          forTab:(DewBrowser*)tab
                      completion:(void (^)(DewBrowser* _Nullable popup, NSString* _Nullable error))completion;

/// A Chrome Web Store extension installed into the shared profile by its id, with no page or prompt shown (an import
/// brings the user's extensions over): the engine installs it from the Web Store itself (patch 0035: the store's signed
/// CRX, checked against `manifest`, the copy another browser has; Chrome's loose check only refuses permissions it
/// doesn't list), so it is a real Web Store install that updates from the store. Queued with the other store jobs.
/// `result`: 'ok', 'already installed', 'error:<Chrome's words>' ('error:Manifest file is invalid': the store's version
/// asks for more), or why it didn't run (no patch 0035: 'error:this engine can't install…'). The tabs and
/// windows Chrome opens for the extension on its own (its welcome or help page) are closed before they reach the delegate:
/// its own pages from now to 10 s after it's in, websites and blank pages from the store's answer to 10 s after. The
/// account's profile closing first answers NO, "account closed".
- (void)installWebStoreExtension:(NSString*)identifier
                        manifest:(NSString*)manifest
                            name:(NSString*)name
                      completion:(void (^)(BOOL installed, NSString* result))completion;

/// Tests: installs a packed extension (.crx) as a file dropped on chrome://extensions (developer mode), accepting
/// Chrome's confirmation; `identifier` is the new extension's.
- (void)testInstallCRXAtPath:(NSString*)path completion:(void (^)(NSString* _Nullable identifier, NSString* _Nullable error))completion;
/// Tests: Chrome checks every extension's update URL now (developerPrivate.autoUpdate) and installs updates.
- (void)testCheckExtensionUpdatesWithCompletion:(void (^)(NSString* _Nullable error))completion;
/// Developer mode's extension diagnostics: evaluates `script` in the shared profile's extension management page
/// (chrome://extensions, where `chrome.developerPrivate` and `chrome.activityLogPrivate` are), awaiting a promise. The
/// completion has the JSON value, or an error.
- (void)evaluateInExtensionManagement:(NSString*)script
                           completion:(void (^)(NSString* _Nullable json, NSString* _Nullable error))completion;

/// Tests: an import's install still has its quiet-tab window open (`installWebStoreExtension:…`).
@property(nonatomic, readonly) BOOL testHasQuietExtensionInstalls;

/// Chrome's own New Tab pages opened within `seconds` (after a Web Store install) are closed silently. Nothing on an
/// engine where Chrome shows nothing after an install (patch 0032 v2, `showsNothingAfterInstalls`).
- (void)suppressPostInstallTabsFor:(NSTimeInterval)seconds;
/// Tests: as `suppressPostInstallTabsFor:` on any engine, so the rule older engines need stays tested.
- (void)testSuppressPostInstallTabsFor:(NSTimeInterval)seconds;

// MARK: Extension side panels (Chromium patch 0014; without it none of these do anything)
/// The loaded CEF framework has patch 0014: requests for extension side panels reach the delegate.
@property(nonatomic, readonly) BOOL extensionSidePanelsSupported;
/// The side panel the extension has for `tab` (its options for that page, else its default ones); `url` nil when it has
/// none there (or it's disabled there, or may not run on a private page). Nil when Chromium doesn't know the page yet
/// (just made) or the extension (not installed or not enabled).
- (nullable DewExtensionSidePanel*)sidePanelForExtension:(NSString*)identifier tab:(DewBrowser*)tab;
/// A click on the extension's action toggles its side panel on `tab` (`openPanelOnActionClick` and a panel there).
- (BOOL)sidePanelOpensOnActionForExtension:(NSString*)identifier tab:(DewBrowser*)tab;
/// Opens the panel page `url` in a new browser handle in `tab`'s profile, as a hosted popup is opened, whose
/// chrome.tabs/windows "current window" is the page Chrome takes as last focused (the page in front) at each call, not
/// the panel's own window, and `tabs.getCurrent()` is undefined, as in Chrome's side panel.
- (void)openHostedExtensionSidePanel:(NSString*)identifier
                                 url:(NSURL*)url
                              forTab:(DewBrowser*)tab
                          completion:(void (^)(DewBrowser* _Nullable panel, NSString* _Nullable error))completion;
/// The app showed (`opened`) or hid the panel `url` for `tab`: `sidePanel.onOpened` / `onClosed`.
- (void)extensionSidePanel:(NSString*)identifier
                       url:(NSURL*)url
                    forTab:(DewBrowser*)tab
              pageSpecific:(BOOL)pageSpecific
                   didOpen:(BOOL)opened;

// MARK: Extensions in isolated profiles (workspaces with separate cookies)
/// Isolated profiles whose Chromium profile has loaded (ProfileKind.isolated ids).
@property(nonatomic, readonly, copy) NSArray<NSString*>* loadedIsolatedProfileIDs;
/// Makes an isolated profile's extensions follow the shared profile (the source): installs the shared extensions in
/// `activeIDs` it lacks (Web Store ones through webstorePrivate on the store in that profile, unpacked ones from
/// their directory), enables `activeIDs`, disables the other shared ones and uninstalls extensions the shared
/// profile no longer has. Serialized with other syncs; `report` lists what happened (one line per action).
- (void)syncExtensionsOfIsolatedProfile:(NSString*)profileID
                              activeIDs:(NSSet<NSString*>*)activeIDs
                             completion:(void (^)(NSArray<NSString*>* report))completion;
/// The profile's folder on disk once its Chromium profile is ready (an isolated one not open yet is opened, as a
/// workspace on it would); nil when it has none (no account's profiles open, quitting) or isn't ready within 30 s. An
/// import puts an extension's own data there before installing it. Once, on the main thread.
- (void)profileFolderForKind:(DewProfileKind)kind
                   profileID:(nullable NSString*)profileID
                  completion:(void (^)(NSString* _Nullable path))completion
    NS_SWIFT_NAME(profileFolder(kind:profileID:completion:));
/// Extensions installed in an isolated profile (diagnostics / tests); nil + error if its management page failed.
- (void)extensionsOfIsolatedProfile:(NSString*)profileID
                         completion:(void (^)(NSArray<DewExtensionInfo*>* _Nullable list, NSString* _Nullable error))completion;

// MARK: Diagnostics
- (NSDictionary<NSString*, id>*)debugInfo;
/// Tests: the profile's values of the prefs that keep Chrome's own password, autofill and translate
/// UI off (name → NSNumber, NSNull if the pref isn't registered); empty if the profile isn't loaded. An incognito profile
/// is never created for this.
- (NSDictionary<NSString*, id>*)chromiumUIPreferencesForProfile:(DewProfileKind)kind profileID:(nullable NSString*)profileID;
/// Tests: sets one of those prefs in a loaded profile. `exempt` YES leaves Chrome's own UI on in that profile (Dew's
/// values aren't applied there again: a positive control); NO ends that, and Dew's values come back as for any change.
- (BOOL)setChromiumPreferenceForTesting:(NSString*)name
                                  value:(BOOL)value
                                profile:(DewProfileKind)kind
                              profileID:(nullable NSString*)profileID
                                 exempt:(BOOL)exempt;
/// Tests: a switch on the browser process's Chromium command line; nil if absent, "" if it has no value.
+ (nullable NSString*)chromiumSwitchValue:(NSString*)name;
/// Tests: CEF's own --disable-features before Dew merged its list in ("" if CEF set none).
+ (NSString*)cefOwnDisabledFeatures;
/// Read-only pump counters and activity age for `dew status`. Main thread.
- (NSDictionary<NSString*, id>*)pumpStatus;
/// Message pump statistics (cumulative): turn durations, what woke each turn, the wait after a turn that used its whole
/// slice, main-thread time between Core Animation commit points. Read by the perf suites; the first read installs the
/// commit-point observer. Each histogram's `recentMaxMs` covers the time since the previous read (every read resets it),
/// so it expects a single reader.
- (NSDictionary<NSString*, id>*)pumpStats;
/// Launch marks (DEW_LAUNCH_MARKS=1): pump turns since the process started (`pumpMs`, `pumpTurns`, `pumpMaxMs`) and the
/// request contexts made (`contexts`, `contextsMs`, main-thread time of the CreateContext calls). Off, the ms and contexts
/// stay 0. Main thread (the pump totals are main-thread state); resets nothing.
+ (NSDictionary<NSString*, id>*)launchStats;
/// Freeze heartbeat: `longTurns` (pump turns that ran 2 s or more), `longestTurnMs`, `longPipeWrites` (browser-pipe writes
/// that took 2 s or more), `reports` (freeze reports written to dew-engine.log), `lastReport` {number, turn, pipeWrite,
/// at, log} once there is one, `watchdogTicks`. Any thread; resets nothing.
- (NSDictionary<NSString*, id>*)pumpFreezes;
/// Main-thread freezes (the main thread 250 ms or more without passing a run-loop checkpoint while awake), counted from
/// `since` (an NSDate: when the recorder was installed): `freezes`, `freezeLengths` (by length; `freezeLengthNames` and
/// `delayNames` give the buckets' order), `longestMs`, `recorded` (records with stacks), `notRecorded` (past the hourly limit),
/// `nestedWaits` (asleep in a run loop the recorder can't see: not freezes), `input` {key, click, scroll, gesture:
/// {count, delays by bucket, maxMs}} (how late input reached the main thread), `checkpoints`, `watcherTicks`,
/// `watcherParks`, `watcherCPUMs` (the watcher thread's CPU time), `timerArmFailures` (freeze timers the kernel refused:
/// the watcher was woken to check by itself instead), `symbolLookups` {count, missed, busy, lastMs,
/// longestMs} (naming the records' frames, shared with the pump heartbeat), `lastRecord` {at, ms}. Only {installed: NO}
/// while it's off (DEW_NO_MAIN_FREEZE=1) or not installed. Any thread; resets nothing.
- (NSDictionary<NSString*, id>*)mainFreezes;
/// Called on the recorder's own thread once per recorded freeze, with {at (NSDate), ms, lines (the record as text: stacks,
/// timings, the Mac's state; no page content), inputWaited, inFront}. One handler; nil removes it.
+ (void)setMainFreezeHandler:(nullable void (^)(NSDictionary<NSString*, id>* record))handler;
/// E2E: the hourly limit starts over.
+ (void)resetMainFreezeBudgetForTesting;
- (NSArray<DewBrowser*>*)allBrowsers;
@end

/// An embedded site's storage-access grant on a top-level site (pending Chromium patch 0054): `site` is the embedded
/// schemeful site ("https://google.com"), `expires` when Chromium drops it (nil: kept until removed).
@interface DewStorageAccessGrant : NSObject
@property(nonatomic, readonly, copy) NSString* site;
@property(nonatomic, readonly, nullable) NSDate* expires;
- (instancetype)initWithSite:(NSString*)site expires:(nullable NSDate*)expires NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Service and shared workers' user agent per site (pending Chromium patch 0076): the table as JSON
/// (`WorkerUserAgentTable.json`), for profiles on disk or off the record. Without the export it's NO and nothing changes.
@interface DewEngineCore (WorkerUserAgents)
@property(class, nonatomic, readonly) BOOL workerUserAgentsSupported;
/// Pending Chromium patch 0076 too: the same table decides pages' main-frame navigations (`dew_site_user_agent_navigations_v1`).
@property(class, nonatomic, readonly) BOOL siteUserAgentNavigationsSupported;
+ (void)setSiteUserAgentNavigations:(BOOL)on;
+ (BOOL)setWorkerUserAgentsJSON:(NSString*)json offTheRecord:(BOOL)offTheRecord NS_SWIFT_NAME(setWorkerUserAgentsJSON(_:offTheRecord:));
@end

/// Third-party cookies per site and the login pop-up rule (pending Chromium patch 0054). Third-party cookies stay
/// blocked by default. Without the patch's exports, `supportsThirdPartyCookiesPerSite` is NO, setters
/// return NO and readers return nothing.
/// Extensions' `chrome.debugger` sessions (Chromium patch 0075): reported to the delegate as they attach and go. Without
/// the patch's exports nothing is reported and `detachExtensionDebugger:` returns NO.
@interface DewEngineCore (ExtensionDebuggers)
@property(nonatomic, readonly) BOOL reportsExtensionDebuggers;
/// Ends the session as the person's cancel does in Chrome: the extension hears `chrome.debugger.onDetach` with
/// "canceled_by_user". NO when it's gone already.
- (BOOL)detachExtensionDebugger:(NSInteger)sessionID;
@end

@interface DewEngineCore (ThirdPartyCookies)
@property(nonatomic, readonly) BOOL supportsThirdPartyCookiesPerSite;
/// Allows third-party cookies while `site`'s site is the page (Chrome's "allow on this site"), or resets that. A private
/// page's profile is reached through one of its open pages (NO when none is open).
- (BOOL)setThirdPartyCookies:(BOOL)allowed
                      onSite:(NSURL*)site
                     profile:(DewProfileKind)kind
                   profileID:(nullable NSString*)profileID NS_SWIFT_NAME(setThirdPartyCookies(_:onSite:profile:profileID:));
- (BOOL)thirdPartyCookiesAllowedOnSite:(NSURL*)site
                               profile:(DewProfileKind)kind
                             profileID:(nullable NSString*)profileID
    NS_SWIFT_NAME(thirdPartyCookiesAllowed(onSite:profile:profileID:));
/// The schemeful sites ("https://fancode.com") where third-party cookies are allowed by a site exception.
- (NSArray<NSString*>*)thirdPartyCookieSitesForProfile:(DewProfileKind)kind
                                             profileID:(nullable NSString*)profileID
    NS_SWIFT_NAME(thirdPartyCookieSites(for:profileID:));
/// The storage-access grants on `site`'s site (a login pop-up's, or a prompt's), unexpired.
- (NSArray<DewStorageAccessGrant*>*)storageAccessGrantsOnSite:(NSURL*)site
                                                     profile:(DewProfileKind)kind
                                                   profileID:(nullable NSString*)profileID
    NS_SWIFT_NAME(storageAccessGrants(onSite:profile:profileID:));
- (BOOL)revokeStorageAccessForSite:(NSString*)embeddedSite
                            onSite:(NSURL*)site
                           profile:(DewProfileKind)kind
                         profileID:(nullable NSString*)profileID
    NS_SWIFT_NAME(revokeStorageAccess(forSite:onSite:profile:profileID:));
@end

NS_ASSUME_NONNULL_END
