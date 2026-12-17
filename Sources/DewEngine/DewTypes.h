// Public value types shared between the ObjC++ engine core and its Swift adapter.
// Must not include C++ or CEF headers (imported by Swift).
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// Mirrors `BrowserState.Fields` in the engine contract (same bit values).
typedef NS_OPTIONS(NSUInteger, DewStateFields) {
  DewStateFieldURL = 1 << 0,
  DewStateFieldTitle = 1 << 1,
  DewStateFieldLoading = 1 << 2,
  DewStateFieldNavigation = 1 << 3,
  DewStateFieldFavicon = 1 << 4,
  DewStateFieldAudio = 1 << 5,
  DewStateFieldFullscreen = 1 << 6,
  DewStateFieldColors = 1 << 7,
  DewStateFieldZoom = 1 << 8,
  DewStateFieldCrash = 1 << 9,
  DewStateFieldMedia = 1 << 10,
  DewStateFieldFocus = 1 << 11,
  DewStateFieldCapture = 1 << 12,
  DewStateFieldPreferredSize = 1 << 13,
  DewStateFieldContent = 1 << 14,  // mainContentLoadedAt / navigationPendingSince
  DewStateFieldDiscard = 1 << 15,
  DewStateFieldScroll = 1 << 16,  // scrollSettles
  DewStateFieldMediaSession = 1 << 17,  // hasMediaSession / mediaSession…
  DewStateFieldDeveloper = 1 << 18,  // runsWithoutDewSite (developer mode)
};

typedef NS_ENUM(NSInteger, DewDisposition) {
  DewDispositionCurrentTab = 0,
  DewDispositionNewForegroundTab,
  DewDispositionNewBackgroundTab,
  DewDispositionNewPopup,
  DewDispositionNewWindow,
  DewDispositionPictureInPicture,
  DewDispositionSaveToDisk,
  DewDispositionOffTheRecord,
  DewDispositionOther,
};

typedef NS_ENUM(NSInteger, DewNavigationPolicy) {
  DewNavigationPolicyAllow = 0,
  DewNavigationPolicyCancel,
  DewNavigationPolicyHandledByApp,
};

typedef NS_ENUM(NSInteger, DewActivationReason) {
  DewActivationReasonPageFocus = 0,
  DewActivationReasonPictureInPictureReturn,
  DewActivationReasonNotificationClick,
  DewActivationReasonExtensionRequest,
  DewActivationReasonOther,
};

/// Media capture kinds (mirrors `MediaCaptureKind`).
typedef NS_OPTIONS(NSUInteger, DewMediaKinds) {
  DewMediaCamera = 1 << 0,
  DewMediaMicrophone = 1 << 1,
  DewMediaScreenVideo = 1 << 2,
  DewMediaScreenAudio = 1 << 3,
};

typedef NS_ENUM(NSInteger, DewPromptKind) {
  DewPromptKindHTTPAuth = 0,
  DewPromptKindCertificateError,
  DewPromptKindClientCertificate,
  DewPromptKindFileChooser,
  DewPromptKindExternalProtocol,
  DewPromptKindMediaCapture,
};

typedef NS_ENUM(NSInteger, DewFileChooserMode) {
  DewFileChooserModeOpen = 0,
  DewFileChooserModeOpenMultiple,
  DewFileChooserModeOpenFolder,
  DewFileChooserModeSave,
};

typedef NS_ENUM(NSInteger, DewColorScheme) {
  DewColorSchemeSystem = 0,
  DewColorSchemeLight,
  DewColorSchemeDark,
};

typedef NS_ENUM(NSInteger, DewContentSetting) {
  DewContentSettingCamera = 0,
  DewContentSettingMicrophone,
  DewContentSettingGeolocation,
  DewContentSettingNotifications,
  DewContentSettingAutoplay,
  DewContentSettingPopups,
  DewContentSettingAds,
  DewContentSettingJavaScript,
  DewContentSettingClipboard,
  DewContentSettingScreenCapture,
  /// Chromium's FEDERATED_IDENTITY_API: whether sites may show FedCM's sign-in prompt on their own (One Tap). A button
  /// the person clicks (FedCM's active mode) isn't held back by it (Chromium's CanBypassPermissionStatusCheck).
  DewContentSettingSignInPrompts,
};

typedef NS_ENUM(NSInteger, DewContentSettingValue) {
  DewContentSettingValueDefault = 0,
  DewContentSettingValueAllow,
  DewContentSettingValueBlock,
  DewContentSettingValueAsk,
};

typedef NS_ENUM(NSInteger, DewOpenDecision) {
  DewOpenDecisionAllow = 0,
  DewOpenDecisionHandled,
  DewOpenDecisionBlock,
};

typedef NS_ENUM(NSInteger, DewProfileKind) {
  DewProfileKindShared = 0,
  DewProfileKindIsolated,
  DewProfileKindIncognito,
};

/// Bitmask of permission kinds (mirrors `PermissionKind`).
typedef NS_OPTIONS(NSUInteger, DewPermissionKinds) {
  DewPermissionCamera = 1 << 0,
  DewPermissionMicrophone = 1 << 1,
  DewPermissionScreenCapture = 1 << 2,
  DewPermissionGeolocation = 1 << 3,
  DewPermissionNotifications = 1 << 4,
  DewPermissionClipboard = 1 << 5,
  DewPermissionMidi = 1 << 6,
  DewPermissionIdleDetection = 1 << 7,
  DewPermissionMultipleDownloads = 1 << 8,
  DewPermissionStorageAccess = 1 << 9,
  DewPermissionLocalFonts = 1 << 10,
  DewPermissionWindowManagement = 1 << 11,
  DewPermissionProtocolHandler = 1 << 12,
  DewPermissionOther = 1 << 13,
  DewPermissionLocalNetwork = 1 << 14,
  DewPermissionLoopbackNetwork = 1 << 15,
  DewPermissionSensors = 1 << 16,
};

typedef NS_ENUM(NSInteger, DewPermissionDecision) {
  DewPermissionDecisionAllow = 0,
  DewPermissionDecisionDeny,
  DewPermissionDecisionDismiss,
};

typedef NS_ENUM(NSInteger, DewJSDialogKind) {
  DewJSDialogKindAlert = 0,
  DewJSDialogKindConfirm,
  DewJSDialogKindPrompt,
  DewJSDialogKindBeforeUnload,
};

typedef NS_ENUM(NSInteger, DewDownloadState) {
  DewDownloadStateInProgress = 0,
  DewDownloadStatePaused,
  DewDownloadStateCompleted,
  DewDownloadStateCancelled,
  DewDownloadStateFailed,
};

/// Safe Browsing's verdict on a download that waits for the user (Chrome holds the file until it's kept or deleted).
typedef NS_ENUM(NSInteger, DewDownloadDanger) {
  DewDownloadDangerNone = 0,
  DewDownloadDangerDangerous,  // malware, a dangerous site, unwanted software…
  DewDownloadDangerUncommon,   // not commonly downloaded
};

NS_SWIFT_UI_ACTOR
/// The page's top edge measured column by column from the top-color capture (`PageTopEdge` in the engine contract): the
/// unified top bar's band continues it. Immutable; equal measurements compare equal.
@interface DewTopEdge : NSObject
/// `columnCount` × 11 floats, sRGB 0...1: mean r g b, first-row r g b, last-row r g b, RMS deviation (channel that varies
/// most), share of pixels within 8/255 of the mean.
@property(nonatomic, readonly) NSData* columns;
@property(nonatomic, readonly) NSInteger columnCount;
/// 6 floats: mean r g b of the first and of the last few pixel columns.
@property(nonatomic, readonly) NSData* ends;
/// Measured part of the page's width (0...1; a classic scrollbar's gutter is left out).
@property(nonatomic, readonly) double start;
@property(nonatomic, readonly) double end;
/// The columns aren't all one color: what the band should show can change with the page's width.
@property(nonatomic, readonly) BOOL varies;
- (instancetype)initWithColumns:(NSData*)columns
                          count:(NSInteger)count
                           ends:(NSData*)ends
                          start:(double)start
                            end:(double)end
                         varies:(BOOL)varies;
@end

@interface DewPopupFeatures : NSObject
@property(nonatomic) BOOL hasX, hasY, hasWidth, hasHeight;
@property(nonatomic) NSInteger x, y, width, height;
@property(nonatomic) BOOL isPopup;
@end

/// A site asks to connect to a device (WebUSB, WebHID, Web Serial, Web Bluetooth) in Chromium's device chooser, which
/// the app shows instead (Chromium patch 0018). `state` is Chromium's chooser (`title`, `options` [{`name`, `connected`,
/// `paired`, `signal`}], `noOptionsText`, `okLabel`, `cancelLabel`, `scanningLabel`, `multiple`, `rescan`,
/// `bothButtonsAlwaysEnabled`, `listDisabled`, `adapterOff`, `notAllowed`, `scanning`); it changes while the chooser is
/// up (`onChange`). `onClose`: the page stopped asking (it went away): answering does nothing then. Answer once; a
/// request dropped unanswered is dismissed.
NS_SWIFT_UI_ACTOR
@interface DewDeviceChooserRequest : NSObject
@property(nonatomic, readonly, copy) NSDictionary<NSString*, id>* state;
@property(nonatomic, readonly) BOOL isFinished;
@property(nonatomic, copy, nullable) void (^onChange)(void);
@property(nonatomic, copy, nullable) void (^onClose)(void);
/// Indices into `state[@"options"]` (none for a prompt whose list is only shown: Allow).
- (void)selectIndices:(NSArray<NSNumber*>*)indices;
- (void)cancel;
/// Closed without choosing (a click beside it).
- (void)dismiss;
- (void)rescan;
@end

/// A site's question Chromium would ask in a dialog of its own, which the app asks instead (Chromium patch 0018):
/// `question[@"kind"]` is `fileAccess` (`files` [{`path`, `name`, `directory`, `access`: read / write / readwrite}]:
/// 1 allow, 0 don't), `fileAccessRestore` (the same, granted before: 2 on every visit, 1 this time, 0 don't),
/// `restrictedFolder` (`directory`: 1 pick another, 0 cancel) or `dangerousFile` (`files`: 1 save anyway, 0 cancel);
/// `origin` the site. Answer once; a question dropped unanswered is dismissed (-1).
NS_SWIFT_UI_ACTOR
@interface DewSiteQuestion : NSObject
@property(nonatomic, readonly, copy) NSDictionary<NSString*, id>* question;
@property(nonatomic, readonly) BOOL hasAnswered;
- (void)answer:(NSInteger)answer;
@end

/// A site's passkey request (WebAuthn) that needs the person, a phone (QR code) or a security key, which the app shows
/// instead of Chromium's dialog (Chromium patch 0029). `state` is patch 0029's JSON (`step`, `create`, `rpId`, `qr`,
/// `securityKeyOnQR`, `bluetoothOn`, `offTheRecord`, `uiDisabled`, `canTryAgain`, `mechanisms` [{`type`, `name`,
/// `displayName`, and for a passkey `source`: "dew", "icloud", "phone", "other"}], `priorityMechanism`,
/// `accounts` [{`name`, `displayName`}], `pin` {`minLength`, `attempts`, `error`},
/// `uvAttempts`, `bioSamples`, `bioSamplesRemaining`); it changes as the request moves on (`onChange`). `onClose`:
/// Chromium closed it (`succeeded`: the page got its passkey). A request dropped open is canceled.
NS_SWIFT_UI_ACTOR
@interface DewPasskeyRequest : NSObject
@property(nonatomic, readonly, copy) NSDictionary<NSString*, id>* state;
@property(nonatomic, readonly) BOOL isClosed;
@property(nonatomic, readonly) BOOL didSucceed;
@property(nonatomic, copy, nullable) void (^onChange)(void);
@property(nonatomic, copy, nullable) void (^onClose)(BOOL succeeded);
/// Patch 0029's `DewWebAuthnAction` and its list index; NO when the step doesn't offer it.
- (BOOL)performAction:(NSInteger)action index:(NSInteger)index;
/// The PIN the person typed (never logged); NO at another step.
- (BOOL)enterPIN:(NSString*)pin;
@end

/// Dew's own passkey store (Chromium patch 0067, docs/passkeys-dew-store.md): Dew answers WebAuthn as the Mac's platform
/// authenticator, keeping the keys itself, in place of Chrome's profile (Touch ID) authenticator. Chromium has checked
/// the page's origin and rpId and made clientDataJSON; the app gets each call (`kind`: "list", "make" or "get", JSON with
/// bytes in base64url) and answers it once with `answer:json:` (on the main thread, also from inside the handler). A
/// call Chromium no longer waits for comes to `cancel` (its answer is then ignored). `available`: the Mac can verify the
/// person (what `isUserVerifyingPlatformAuthenticatorAvailable` says). Without a handler every call answers an error.
NS_SWIFT_UI_ACTOR
@interface DewPasskeyStore : NSObject
/// The engine has patch 0067 (and 0029, whose card shows the steps), and DEW_ENGINE_NO_PASSKEY_STORE isn't set.
@property(class, nonatomic, readonly) BOOL isSupported;
+ (void)setRequestHandler:(nullable void (^)(NSInteger token, NSString* kind, NSData* json))request
                   cancel:(nullable void (^)(NSInteger token))cancel
                available:(nullable BOOL (^)(void))available;
+ (void)answer:(NSInteger)token json:(NSData*)json;
@end

/// A pending permission prompt. `respond` must be called exactly once; if the object is
/// deallocated without a response the request is dismissed.
NS_SWIFT_UI_ACTOR
@interface DewPermissionRequest : NSObject
@property(nonatomic, readonly, nullable) NSURL* origin;
@property(nonatomic, readonly) DewPermissionKinds kinds;
@property(nonatomic, readonly) BOOL isMediaRequest;
@property(nonatomic, readonly) BOOL hasResponded;
/// An Allow without `remember` grants this time only (Chrome's "Allow this time", Chromium patch 0033): every kind asked
/// can be granted once (location; not notifications or clipboard) and the engine has the patch. NO: an Allow is kept.
@property(nonatomic, readonly) BOOL canAllowOnce;
/// Allow: with `remember`, or when `canAllowOnce` is NO, kept for the site; otherwise for this visit only.
- (void)respondWithDecision:(DewPermissionDecision)decision remember:(BOOL)remember;
/// Dew's own no to a question nobody saw (a page no window shows): dismissed, as a Don't allow without Remember, but
/// the site's count of turned-down asks is put back as it was, so it never adds to Chrome's block of a site turned down
/// three times (no asks for 7 days).
- (void)dismissUnseen;
/// Called (once, on the main thread) when Chrome closed the prompt before it was answered (the asking frame navigated or
/// went away: `OnDismissPermissionPrompt`). Whoever shows it takes it down; an answer after does nothing.
@property(nonatomic, copy, nullable) void (^onEngineClose)(void);
@end

/// A page whose renderer stopped answering (15 s after a person's input). `keepWaiting` once; `terminate` also after it
/// (the page may still be stuck); dropping the object answers nothing (the engine keeps waiting, without asking).
NS_SWIFT_UI_ACTOR
@interface DewUnresponsiveRequest : NSObject
/// Keep waiting: still stuck after the hang delay, the page is reported again (a new request).
- (void)keepWaiting;
/// Ends the renderer (`renderProcessTerminated` follows, for every page in it).
- (void)terminate;
@end

NS_SWIFT_UI_ACTOR
@interface DewJSDialogRequest : NSObject
@property(nonatomic, readonly) DewJSDialogKind kind;
@property(nonatomic, readonly, nullable) NSURL* origin;
@property(nonatomic, readonly, copy) NSString* message;
@property(nonatomic, readonly, copy) NSString* defaultPrompt;
/// A beforeunload question asked for a reload of the page (rather than leaving it).
@property(nonatomic, readonly) BOOL isReload;
@property(nonatomic, readonly) BOOL hasResponded;
/// Called (once, on the main thread) when the engine ended the dialog before it was answered: the page went to another
/// site or closed. It was answered "cancel"; whoever shows it takes it down.
@property(nonatomic, copy, nullable) void (^onEngineCancel)(void);
- (void)respondAccept:(BOOL)accept text:(nullable NSString*)text;
@end

/// HTTP auth, certificate error, client certificate, file chooser, external protocol and media capture
/// prompts. Exactly one `respond…` call (matching `kind`) is expected; dropping the object cancels.
NS_SWIFT_UI_ACTOR
@interface DewPromptRequest : NSObject
@property(nonatomic, readonly) DewPromptKind kind;
@property(nonatomic, readonly, nullable) NSURL* url;
@property(nonatomic, readonly, nullable) NSURL* origin;
@property(nonatomic, readonly, copy) NSString* realm;
@property(nonatomic, readonly) BOOL forProxy;
@property(nonatomic, readonly) NSInteger errorCode;
@property(nonatomic, readonly, copy) NSString* errorDescription;
/// A certificate error on a host that only allows secure connections (HSTS): it can't be continued past.
@property(nonatomic, readonly) BOOL strict;
/// A certificate error's server certificate (DER), when Chromium gave it.
@property(nonatomic, readonly, nullable, copy) NSData* serverCertificate;
@property(nonatomic, readonly, copy) NSString* host;
@property(nonatomic, readonly, copy) NSArray<NSString*>* certificateSubjects;
@property(nonatomic, readonly) DewFileChooserMode fileMode;
@property(nonatomic, readonly, copy) NSString* title;
@property(nonatomic, readonly, copy) NSString* defaultPath;
@property(nonatomic, readonly, copy) NSArray<NSString*>* acceptTypes;
@property(nonatomic, readonly) BOOL userGesture;
@property(nonatomic, readonly) DewMediaKinds mediaKinds;
/// What the person is asked for: `mediaKinds` but camera / microphone the site already allows (an earlier "Allow",
/// Website settings).
@property(nonatomic, readonly) DewMediaKinds mediaAskKinds;
/// The site already allows everything asked for: answer without a prompt.
@property(nonatomic, readonly) BOOL mediaPreapproved;
/// A camera / microphone kind is blocked for the site (its setting, the default): refused without a prompt unless the
/// app's own settings for the site allow it.
@property(nonatomic, readonly) BOOL mediaBlocked;
/// The top-level site the answer is kept for (nil: unknown, e.g. an about:blank page — asked every time).
@property(nonatomic, readonly, nullable) NSURL* mediaSite;
/// Camera / microphone only, for a known site that is asked something (`mediaAskKinds`), and the engine has Chromium
/// patch 0033: an Allow without `remember` grants this visit only (Chrome's in-memory "Allow this time"). NO: an Allow
/// is kept for the site (or, the site already allowing it, nothing is asked of it).
@property(nonatomic, readonly) BOOL mediaCanAllowOnce;
/// Reads the site's camera / microphone settings again (`mediaBlocked`, `mediaAskKinds`, `mediaPreapproved`): the app
/// may have just written some (its own settings for the site).
- (void)refreshMediaFromSettings;
@property(nonatomic, readonly) BOOL hasResponded;
- (void)respondUsername:(nullable NSString*)username password:(nullable NSString*)password;
- (void)respondProceed:(BOOL)proceed;
- (void)respondSelectedIndex:(NSInteger)index;  // -1 == continue without certificate
- (void)respondFileURLs:(nullable NSArray<NSURL*>*)urls;
- (void)respondOpen:(BOOL)open remember:(BOOL)remember;
/// The person answered (before macOS is asked): a later change of the site's camera / microphone settings wins.
- (void)noteMediaAnswered;
- (void)respondMediaAllowed:(DewMediaKinds)allowed remember:(BOOL)remember;
/// A screen share the app picks the source of (Chromium patch 0053): what the page asked for (the engine's JSON:
/// thisTab, audio, surface, excludeSelf, excludeMonitor, excludeSystemAudio, windowAudio, systemAudioSupported,
/// windowSound); nil for any other request, or an engine without the patch.
@property(nonatomic, readonly, copy, nullable) NSDictionary<NSString*, id>* displayHints;
/// Answers a `displayHints` request with a source: `kind` 1 the page of CEF browser `page`, 2 a window, 3 a screen
/// (macOS's picker opens next; its Cancel refuses the page). YES when the engine took it; NO refuses the page.
- (BOOL)respondShareKind:(NSInteger)kind page:(NSInteger)page sound:(BOOL)sound;
- (void)cancel;
/// Called once if the request is canceled before it's answered (its page closed): what the app showed for it goes.
@property(nonatomic, copy, nullable) void (^onCancel)(void);
@end

NS_SWIFT_UI_ACTOR
@interface DewDownload : NSObject
@property(nonatomic, readonly) NSInteger identifier;
@property(nonatomic, readonly, nullable) NSURL* url;
@property(nonatomic, readonly, copy) NSString* suggestedFilename;
@property(nonatomic, readonly, nullable) NSURL* destination;
@property(nonatomic, readonly) int64_t receivedBytes;
@property(nonatomic, readonly) int64_t totalBytes;
@property(nonatomic, readonly) DewDownloadState state;
@property(nonatomic, readonly, copy) NSString* failureReason;
@property(nonatomic, readonly, copy) NSString* mimeType;
/// CEF browser identifier of the page that started the download (0 if unknown).
@property(nonatomic, readonly) NSInteger browserIdentifier;
/// Needs Chromium patch 0007 (docs/engine-cef-patches); always None on a CEF without it.
@property(nonatomic, readonly) DewDownloadDanger danger;
- (void)cancel;
- (void)pause;
- (void)resume;
/// Keeps a download Safe Browsing flagged (`danger` != None); `cancel` deletes it. NO if Chrome had nothing to keep.
- (BOOL)keepDangerous;
@end

NS_SWIFT_UI_ACTOR
@interface DewContextMenuContext : NSObject
@property(nonatomic, copy, nullable) NSURL* linkURL;
@property(nonatomic, copy, nullable) NSURL* imageURL;
@property(nonatomic, copy, nullable) NSString* selectionText;
@property(nonatomic) BOOL isEditable;
@property(nonatomic, copy, nullable) NSURL* pageURL;
/// Where the menu was opened: the page view's points from its top-left ("Send to Agent" picks what's there).
@property(nonatomic) CGPoint point;
@end

/// An empty identifier is a separator.
NS_SWIFT_UI_ACTOR
@interface DewContextMenuAction : NSObject
@property(nonatomic, copy) NSString* identifier;
@property(nonatomic, copy) NSString* title;
/// With the selection's own items (after Copy, where Chrome puts its search item), not in Dew's group at the top.
@property(nonatomic) BOOL withSelection;
- (instancetype)initWithIdentifier:(NSString*)identifier title:(NSString*)title;
@end

NS_SWIFT_UI_ACTOR
@interface DewNavigationEntry : NSObject
@property(nonatomic) NSInteger offset;
@property(nonatomic, copy, nullable) NSURL* url;
@property(nonatomic, copy) NSString* title;
@end

typedef NS_ENUM(NSInteger, DewCookieSameSite) {
  DewCookieSameSiteUnspecified = 0,
  DewCookieSameSiteNone,
  DewCookieSameSiteLax,
  DewCookieSameSiteStrict,
};

typedef NS_ENUM(NSInteger, DewCookiePriority) {
  DewCookiePriorityLow = -1,
  DewCookiePriorityMedium = 0,
  DewCookiePriorityHigh = 1,
};

/// A cookie as Chromium stores it (CefCookie). `domain` has a leading "." for domain cookies and is the bare host for
/// host-only cookies (docs/cookies.md).
NS_SWIFT_UI_ACTOR
@interface DewCookie : NSObject
@property(nonatomic, copy) NSString* name;
@property(nonatomic, copy) NSString* value;
@property(nonatomic, copy) NSString* domain;
@property(nonatomic, copy) NSString* path;
@property(nonatomic) BOOL secure;
@property(nonatomic) BOOL httpOnly;
@property(nonatomic) DewCookieSameSite sameSite;
@property(nonatomic) DewCookiePriority priority;
/// nil = session cookie.
@property(nonatomic, copy, nullable) NSDate* expires;
/// Reported by Chromium. On import CEF 154 ignores `creation`, `lastAccess` and `priority` (the cookie gets the import
/// time and medium priority; verified by the cookieimport self-test); they are passed anyway.
@property(nonatomic, copy, nullable) NSDate* creation;
@property(nonatomic, copy, nullable) NSDate* lastAccess;
/// Import only: URL the cookie is set against (its scheme becomes Chromium's source scheme). nil = https for Secure
/// cookies, http otherwise, on the cookie's host and path.
@property(nonatomic, copy, nullable) NSURL* sourceURL;
@end

NS_SWIFT_UI_ACTOR
@interface DewUserScript : NSObject
@property(nonatomic, copy) NSString* name;
@property(nonatomic, copy) NSString* source;
@property(nonatomic) BOOL atDocumentStart;
@property(nonatomic) BOOL allFrames;
/// Chrome match patterns; empty == all http(s) pages.
@property(nonatomic, copy) NSArray<NSString*>* matches;
/// Also blank and srcdoc frames, by the origin they inherit (`UserScript.matchAboutBlank`).
@property(nonatomic) BOOL matchAboutBlank;
/// A prelude shared with other scripts by name (`UserScript.Prelude`), or nil: `source` is then the script without it.
@property(nonatomic, copy, nullable) NSString* preludeName;
@property(nonatomic, copy, nullable) NSString* preludeSource;
@end

/// Installed extension as reported by Chromium's extension system.
NS_SWIFT_UI_ACTOR
@interface DewExtensionInfo : NSObject
@property(nonatomic, copy) NSString* identifier;
@property(nonatomic, copy) NSString* name;
@property(nonatomic, copy) NSString* version;
@property(nonatomic, copy) NSString* extensionDescription;
@property(nonatomic) BOOL enabled;
@property(nonatomic, copy, nullable) NSData* iconPNG;
@property(nonatomic) BOOL hasPopup;
@property(nonatomic, copy, nullable) NSString* popupPath;
@property(nonatomic, copy, nullable) NSURL* optionsURL;
@property(nonatomic, copy, nullable) NSURL* homepageURL;
@property(nonatomic) BOOL unpacked;
@property(nonatomic, copy) NSArray<NSString*>* permissions;
/// Its API permissions by name ("cookies", "tabs") and its host permissions as patterns ("<all_urls>",
/// "https://*.example.com/*"), as chrome.management gives them.
@property(nonatomic, copy) NSArray<NSString*>* apiPermissions;
@property(nonatomic, copy) NSArray<NSString*>* hostPermissions;
/// chrome.management answered for it: its permissions above are what it has (else unknown, treated as reaching sites).
@property(nonatomic) BOOL permissionsKnown;
/// Chrome turned it off until the user accepts what its update asks for (Chrome's "permissions increase").
@property(nonatomic) BOOL needsPermissionApproval;
/// What the update asks for, in Chrome's words ("Read and change all your data on all websites"); empty unless
/// `needsPermissionApproval`.
@property(nonatomic, copy) NSArray<NSString*>* addedPermissions;
@end

/// Per-tab extension action state (chrome.action.*).
NS_SWIFT_UI_ACTOR
@interface DewExtensionActionState : NSObject
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy, nullable) NSData* iconPNG;
@property(nonatomic, copy) NSString* badgeText;
/// Nil: the extension didn't set one (drawn with the default badge color).
@property(nonatomic, strong, nullable) NSColor* badgeBackground;
/// Nil: the extension didn't set one (drawn in the color that contrasts most with the background).
@property(nonatomic, strong, nullable) NSColor* badgeTextColor;
/// The icon is one the extension set (setIcon), not its manifest's.
@property(nonatomic) BOOL iconIsDynamic;
@property(nonatomic) BOOL hasPopup;
@property(nonatomic, copy, nullable) NSString* popupURL;
@property(nonatomic) BOOL enabled;
@end

typedef NS_ENUM(NSInteger, DewExtensionPromptKind) {
  /// An extension's `chrome.permissions.request`, or a re-enable that grants new permissions: "Allow" / "Deny".
  DewExtensionPromptKindPermissions = 0,
  /// A removal Dew didn't decide itself: `chrome.management.uninstall` / `uninstallSelf({showConfirmDialog})`, or one
  /// from a chrome://extensions page in a Dew tab: "Remove" / "Cancel".
  DewExtensionPromptKindRemoval = 1,
};

/// A confirmation Chrome asks Dew for instead of making its dialog (engine patch 0032): answered with the user's choice
/// in Dew's prompt.
NS_SWIFT_UI_ACTOR
@interface DewExtensionPrompt : NSObject
@property(nonatomic, readonly) DewExtensionPromptKind kind;
/// The extension Chrome names, and its id.
@property(nonatomic, readonly, copy) NSString* extensionName;
@property(nonatomic, readonly, copy, nullable) NSString* extensionID;
/// Chrome's lines under its title, in its words (permissions asked for; who asks to remove it).
@property(nonatomic, readonly, copy) NSArray<NSString*>* lines;
@property(nonatomic, readonly) BOOL hasResponded;
/// Called once if Chrome stops waiting before it's answered (the extension's page closed).
@property(nonatomic, copy, nullable) void (^endedHandler)(void);
- (void)respondAllow:(BOOL)allow;
@end

/// An extension's side panel for a page (chrome.sidePanel, Chromium patch 0014).
NS_SWIFT_UI_ACTOR
@interface DewExtensionSidePanel : NSObject
/// The panel page (chrome-extension://<id>/<path>, the query included); nil: the extension has no panel for the page.
@property(nonatomic, copy, nullable) NSURL* url;
/// From options for that page (`sidePanel.setOptions({tabId})`); NO: the extension's default panel.
@property(nonatomic) BOOL pageSpecific;
/// NO: the page is private and the extension may not run in incognito yet (opening the panel allows it, as a popup does).
@property(nonatomic) BOOL allowedHere;
@end

/// A pending Chrome Web Store install (webstorePrivate) waiting for the Dew prompt.
NS_SWIFT_UI_ACTOR
@interface DewExtensionInstallRequest : NSObject
@property(nonatomic, readonly, copy) NSString* extensionID;
@property(nonatomic, readonly, copy) NSString* name;
@property(nonatomic, readonly, copy, nullable) NSData* iconPNG;
@property(nonatomic, readonly, copy) NSArray<NSString*>* permissions;
@property(nonatomic, readonly) BOOL hasResponded;
/// Chromium asked Dew instead of making its own dialog (patch 0032): this answer is the install's only confirmation,
/// so nobody to ask means no.
@property(nonatomic, readonly) BOOL finalConfirmation;
/// A Web Store theme, which Dew doesn't install: the engine has already declined it (the store's call ended as
/// canceled), so the app only says so, and any answer does nothing.
@property(nonatomic, readonly) BOOL declinedTheme;
- (void)respondInstall:(BOOL)install;
@end

/// Load unpacked's error for a theme's folder, which Dew doesn't load (ExtensionsController maps it to
/// ThemeNotSupportedError).
FOUNDATION_EXPORT NSString* const DewThemesNotSupported;

NS_ASSUME_NONNULL_END
