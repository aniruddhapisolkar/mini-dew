// One Chromium (Chrome-style) browser hosted in a Dew-owned NSView.
// Must not include C++ or CEF headers (imported by Swift).
#import <Cocoa/Cocoa.h>
#import <DewEngine/DewTypes.h>

NS_ASSUME_NONNULL_BEGIN

@class DewBrowser;

/// Limit total clipping between Chromium's viewport and the visible card during a divider drag.
static const CGFloat DewDividerMaxOverhang = 10;

typedef NS_ENUM(NSInteger, DewPageWidthFitReading) {
  DewPageWidthFitReadingUnavailable,
  DewPageWidthFitReadingLocked,
  DewPageWidthFitReadingMeasured,
  DewPageWidthFitReadingTimedOut,
};

NS_SWIFT_UI_ACTOR
@protocol DewBrowserDelegate <NSObject>
- (void)browser:(DewBrowser*)browser didChangeState:(DewStateFields)fields;
- (void)browserDidStartMainDocument:(DewBrowser*)browser;
/// A main-frame navigation was canceled before it committed (ERR_ABORTED: stopped, replaced by another navigation, or a
/// download). Not an error for the page: nothing is shown for it.
- (void)browserDidCancelMainFrameNavigation:(DewBrowser*)browser;
- (void)browser:(DewBrowser*)browser didUpdateFavicon:(nullable NSImage*)image;
- (DewOpenDecision)browser:(DewBrowser*)browser
              willOpenURL:(nullable NSURL*)url
              disposition:(DewDisposition)disposition
                 features:(DewPopupFeatures*)features
              userGesture:(BOOL)userGesture;
- (void)browser:(DewBrowser*)browser
    didOpenChild:(DewBrowser*)child
     disposition:(DewDisposition)disposition
        features:(DewPopupFeatures*)features;
/// A link Chromium opens by its address with no `window.opener` (`OnOpenURLFromTab`: a ⌘-, ⇧-, ⌘⌥- or middle-click),
/// after `willOpenURL` allowed it. YES: the app opened it as a page of its own; NO: the browser makes it its child.
- (BOOL)browser:(DewBrowser*)browser opensURLInNewPage:(NSURL*)url disposition:(DewDisposition)disposition;
- (DewNavigationPolicy)browser:(DewBrowser*)browser
      decidePolicyForURL:(NSURL*)url
             isMainFrame:(BOOL)isMainFrame
             userGesture:(BOOL)userGesture
              isRedirect:(BOOL)isRedirect
              transition:(NSString*)transition;
- (void)browserDidRequestClose:(DewBrowser*)browser;
- (void)browserDidClose:(DewBrowser*)browser;
- (void)browser:(DewBrowser*)browser requestsPermission:(DewPermissionRequest*)request;
- (void)browser:(DewBrowser*)browser requestsPrompt:(DewPromptRequest*)request;
- (void)browser:(DewBrowser*)browser requestsActivation:(DewActivationReason)reason detail:(NSString*)detail;
- (void)browser:(DewBrowser*)browser didHoverLink:(nullable NSURL*)url;
- (void)browser:(DewBrowser*)browser renderProcessTerminated:(NSString*)reason;
/// The page stopped taking input (`DewUnresponsiveRequest`); Chrome's own "Page unresponsive" dialog never shows.
- (void)browser:(DewBrowser*)browser becameUnresponsive:(DewUnresponsiveRequest*)request;
/// A page reported unresponsive takes input again (or was hidden: the hang monitor doesn't watch hidden pages).
- (void)browserBecameResponsive:(DewBrowser*)browser;
/// The user changed a field in one of the page's frames (a trusted `input` event), once per frame document.
- (void)browserUserDidEdit:(DewBrowser*)browser;
- (BOOL)browser:(DewBrowser*)browser requestsJSDialog:(DewJSDialogRequest*)request;
- (void)browser:(DewBrowser*)browser findResultCount:(NSInteger)count activeOrdinal:(NSInteger)ordinal final:(BOOL)isFinal;
- (BOOL)browser:(DewBrowser*)browser handleKeyEvent:(NSEvent*)event preDispatch:(BOOL)preDispatch;
- (void)browser:(DewBrowser*)browser didChangeFocus:(BOOL)focused;
- (NSArray<DewContextMenuAction*>*)browser:(DewBrowser*)browser contextMenuActionsForContext:(DewContextMenuContext*)context;
- (void)browser:(DewBrowser*)browser didSelectContextMenuAction:(NSString*)identifier context:(DewContextMenuContext*)context;
- (void)browser:(DewBrowser*)browser
    didReceiveScriptMessage:(NSString*)name
                       body:(NSString*)body
                     origin:(nullable NSURL*)origin
                isMainFrame:(BOOL)isMainFrame;
@optional
/// A committed content-view resize or a change in whether the browser is shown.
- (void)browserPageWidthFitViewportChanged:(DewBrowser*)browser;
- (void)browserPageWidthFitRendererLayoutChanged:(DewBrowser*)browser;
- (void)browserPageWidthFitMotionEnded:(DewBrowser*)browser;
/// Chromium released temporary fit at navigation or in response to another zoom.
- (void)browser:(DewBrowser*)browser didEndPageWidthFitForManualZoom:(BOOL)manualZoom;
/// A device chooser (Chromium patch 0018); unimplemented → canceled.
- (void)browser:(DewBrowser*)browser requestsDeviceChooser:(DewDeviceChooserRequest*)request;
/// A question about files (Chromium patch 0018); unimplemented → dismissed.
- (void)browser:(DewBrowser*)browser asksSiteQuestion:(DewSiteQuestion*)question;
/// A passkey request that needs the person (Chromium patch 0029); unimplemented → canceled.
- (void)browser:(DewBrowser*)browser requestsPasskey:(DewPasskeyRequest*)request;
/// FedCM's account chooser for this page doesn't fit whole in it and asks for the page to be `width` points wide
/// (Chromium patch 0059). YES: the app widens it, and the chooser waits hidden until it fits; NO (or
/// unimplemented): not now, the chooser shows at once, over the page's edge (asked again when it's next laid out).
/// `width` 0: the chooser that was given room is gone.
- (BOOL)browser:(DewBrowser*)browser fedcmChooserWantsWidth:(CGFloat)width;
/// A frame of this page asked for its cookies (`requestStorageAccess()`) and Chromium refused without asking (pending
/// patch 0054): `site` is the frame's schemeful site, `topLevelSite` the page's. `reason` 1: cookies blocked for that
/// site, 2: no click in the frame, 3: the site was never visited as a page.
- (void)browser:(DewBrowser*)browser
    storageAccessRefusedForSite:(NSString*)site
                         onSite:(NSString*)topLevelSite
                         reason:(NSInteger)reason;
/// A login pop-up this page opened gave `site` its cookies on `topLevelSite` for a while (patch 0054's pop-up rule).
- (void)browser:(DewBrowser*)browser storageAccessGrantedToSite:(NSString*)site onSite:(NSString*)topLevelSite;
/// The page's passkey autofill request (a conditional `navigator.credentials.get`) has these passkeys to offer under
/// its sign-in field (Chromium patch 0067): each {`id` (credential id, base64url), `userId`, `rpId`, `name`,
/// `displayName`, `source` ("dew", "icloud", "phone", "other")}. `otherDevice`: a phone or security key can answer too.
/// Picked with `selectPasskey:`; replaced by the next call, gone at `browserPasskeysEnded:` or the next page.
- (void)browser:(DewBrowser*)browser
    offersPasskeys:(NSArray<NSDictionary<NSString*, id>*>*)passkeys
       otherDevice:(BOOL)otherDevice;
/// The page's passkey autofill request ended (aborted by the page).
- (void)browserPasskeysEnded:(DewBrowser*)browser;
@end

NS_SWIFT_UI_ACTOR
@interface DewBrowser : NSObject

- (instancetype)init NS_UNAVAILABLE;

/// Stable identifier assigned by the engine at creation (never reused within a process).
@property(nonatomic, readonly) NSInteger handleIdentifier;
/// CEF browser identifier (== extension API tabId). 0 until Chromium created the browser.
@property(nonatomic, readonly) NSInteger cefIdentifier;
/// The app can't keep the width it promised this page's FedCM chooser (`browser:fedcmChooserWantsWidth:`): the chooser
/// shows at once in the page as it is. `forGood` (the person resized the pane): it isn't asked about again; otherwise
/// it is, when next laid out. Nothing without patch 0059 or a promise.
- (void)fedcmRoomWithdrawnForGood:(BOOL)forGood;
@property(nonatomic, readonly) DewProfileKind profileKind;
@property(nonatomic, readonly, copy, nullable) NSString* profileIdentifier;
/// The view to embed. Stable for the browser's lifetime.
@property(nonatomic, readonly) NSView* hostView;
@property(nonatomic, weak, nullable) id<DewBrowserDelegate> delegate;
/// The page that asked for this browser when Chromium made it for that page (FedCM's IdP sign-in pop-up, patch 0055):
/// the app presents it over that page, not over whichever page has the focus. Nil for any other browser Chromium makes
/// (an extension's `tabs.create` / `windows.create`).
@property(nonatomic, readonly, weak, nullable) DewBrowser* unparentedOpener;
/// For a browser Chromium made by itself: the extension that opened it (its `tabs.create` / `windows.create`), from
/// Chromium's tag (patch 0060: `tagged`, and `byClick` when the person's click asked for it), else the extension an
/// import was installing then (`-[DewEngineCore quietInstallOwningTabURL:]`). Nil when neither knows.
- (nullable NSString*)extensionOpenerByClick:(nullable BOOL*)byClick tagged:(nullable BOOL*)tagged
    NS_SWIFT_NAME(extensionOpener(byClick:tagged:));
/// When YES, non-redirect http/https subframe navigations skip the delegate's `decidePolicyForURL:` bridge.
@property(nonatomic) BOOL skipsSimpleSubframePolicy;
/// When YES, this hidden spare is speculatively preloading a URL, so every subframe navigation bypasses
/// `skipsSimpleSubframePolicy` and runs through `decidePolicyForURL:`.
@property(nonatomic) BOOL speculativePreload;
/// Developer mode's "Run this page without Dew": the site (registrable domain) whose documents in this page get none of
/// Dew's page scripts, observers, passkey stand-ins or field scripts, in any frame (the renderer helper's "dew.nodew");
/// nil when off. It ends when a main-frame navigation goes to another site (`OnBeforeBrowse`) or the page closes.
@property(nonatomic, readonly, copy, nullable) NSString* runsWithoutDewSite;
/// Turns it on for `site` (every frame is told, the page reloads), or off with nil (the page reloads with Dew).
- (void)setRunsWithoutDewSite:(nullable NSString*)site;
/// The site of a host (the app's registrable domain), for "Run this page without Dew"'s visit. Set by the app.
@property(class, nonatomic, copy, nullable) NSString* _Nonnull (^siteOfHost)(NSString* _Nonnull host);
/// True for helper browsers the engine uses internally (never shown to the app).
@property(nonatomic, readonly) BOOL isInternal;

// State (see BrowserState in the engine contract).
@property(nonatomic, readonly, copy, nullable) NSURL* url;
@property(nonatomic, readonly, copy) NSString* title;
/// The URL that was current when `title` last changed (nil until a title arrives for the current document).
@property(nonatomic, readonly, copy, nullable) NSURL* titleURL;
@property(nonatomic, readonly) BOOL isLoading;
@property(nonatomic, readonly) double progress;
@property(nonatomic, readonly) BOOL canGoBack;
@property(nonatomic, readonly) BOOL canGoForward;
@property(nonatomic, readonly, copy, nullable) NSURL* faviconURL;
@property(nonatomic, readonly) BOOL isAudible;
@property(nonatomic, readonly) BOOL isMuted;
@property(nonatomic, readonly) BOOL isFullscreen;
@property(nonatomic, readonly, nullable) NSColor* themeColor;
@property(nonatomic, readonly, nullable) NSColor* pageTopColor;
/// The same capture measured column by column (the unified top bar's band); nil until measured.
@property(nonatomic, readonly, nullable) DewTopEdge* topEdge;
/// A painted top capture of the current document has been analyzed.
@property(nonatomic, readonly) BOOL topEdgeSampled;
/// The committed main document's URL (from its load start; `url` can already show a pending navigation).
@property(nonatomic, readonly, copy, nullable) NSURL* documentURL;
/// The address of the frame that has the keyboard (CEF `GetFocusedFrame`): the page's, one of its frames', or an
/// extension's frame in it (a password manager's menu). Nil when the browser has none.
@property(nonatomic, readonly, copy, nullable) NSURL* focusedFrameURL;
/// The page the accepted top measurement was captured on (the main frame's committed URL then, same-document
/// navigations included); nil when unknown.
@property(nonatomic, readonly, copy, nullable) NSURL* topEdgePageURL;
/// Bumped by every accepted top measurement (not by color reports from the page).
@property(nonatomic, readonly) NSUInteger topEdgeSampleSerial;
/// The page's top / theme / background colors when the last measurement was accepted (no background when it was the
/// default canvas).
@property(nonatomic, readonly, nullable) NSColor* topEdgeSampleTopColor;
@property(nonatomic, readonly, nullable) NSColor* topEdgeSampleThemeColor;
@property(nonatomic, readonly, nullable) NSColor* topEdgeSampleBackgroundColor;
/// The page is scrolled away from its top: its top color (sampled only at the top of the document) isn't measured.
@property(nonatomic, readonly) BOOL pageScrolledFromTop;
/// Scrolls of the page that ended (the renderer's settle report), counted; `DewStateFieldScroll` when it grows.
@property(nonatomic, readonly) NSUInteger scrollSettles;
/// Scrolled from the top: the color under the top bar, from the page's layout (nil: unknown, or `underBarShowsTop`).
@property(nonatomic, readonly, nullable) NSColor* underBarColor;
/// Scrolled from the top, what was under the top bar at the top is under it again (a header still in view, a sticky one).
@property(nonatomic, readonly) BOOL underBarShowsTop;
/// `pageBackgroundColor` is the default canvas: the page sets no background of its own.
@property(nonatomic, readonly) BOOL pageBackgroundIsDefault;
/// The request the delegate's `decidePolicyForURL:` is asked about: its method, uppercase ("GET", "POST", "HEAD"…),
/// and whether it has a body. Valid during that call.
@property(nonatomic, readonly, copy) NSString* policyMethod;
@property(nonatomic, readonly) BOOL policyHasBody;
/// The request is a history step (Back, Forward, a history entry: Chromium's forward/back transition qualifier).
@property(nonatomic, readonly) BOOL policyIsBackForward;
/// The accepted top capture saw only the window's default background while the page was loading.
@property(nonatomic, readonly) BOOL topEdgeIsProvisional;
/// The page's background color (body / root, else the default canvas color).
@property(nonatomic, readonly, nullable) NSColor* pageBackgroundColor;
@property(nonatomic, readonly) double zoomLevel;
@property(nonatomic, readonly) BOOL isCrashed;
/// Freed in place (Chromium patch 0009, -discard) and not loading again yet: no document, its history kept.
@property(nonatomic, readonly) BOOL isDiscarded;
@property(nonatomic, readonly) NSInteger errorCode;  // 0 == no error
@property(nonatomic, readonly, copy, nullable) NSString* errorDescription;
@property(nonatomic, readonly, copy, nullable) NSURL* failedURL;
/// The failed request was sent with POST (a form): loading it again would send the form again.
@property(nonatomic, readonly) BOOL failedLoadWasPost;
/// Main-frame load failures so far (`onLoadError`, never ERR_ABORTED).
@property(nonatomic, readonly) NSInteger loadFailureCount;
/// When the main frame's current document reached DOMContentLoaded (its HTML is parsed: the main content is in), at the
/// latest its full load; nil before, after a failed load, and from the next document's commit until it gets there.
@property(nonatomic, readonly, copy, nullable) NSDate* mainContentLoadedAt;
/// A main-frame navigation started and nothing has committed (nor failed, nor been aborted, nor stopped) since: when it started (its
/// redirects keep the time); nil otherwise.
@property(nonatomic, readonly, copy, nullable) NSDate* navigationPendingSince;
/// Where that pending navigation is going (after its redirects so far); nil when none is pending. No notification of its
/// own: a redirect changes it silently.
@property(nonatomic, readonly, copy, nullable) NSURL* pendingNavigationURL;
@property(nonatomic, readonly) BOOL hasVideo;
/// A video with media keys (EME / Widevine), playing or paused, in any of the page's frames: no page captures then (a
/// capture takes protected video off its own layer on screen for that frame: it blinks).
@property(nonatomic, readonly) BOOL hasProtectedVideo;
@property(nonatomic, readonly) BOOL isInPictureInPicture;
/// A video in one of the page's frames is playing now (not paused, not ended, with a frame to show): its frames are
/// being drawn. Told with `DewStateFieldMedia`, only as it starts or stops, never per frame.
@property(nonatomic, readonly) BOOL hasPlayingVideo;
/// The page's media session (the sidebar's player card): sound the person could hear started in one of its frames, and
/// that media hasn't ended or left; it stays through a pause. The frame playing now, else the one that played last.
/// Told with `DewStateFieldMediaSession`.
@property(nonatomic, readonly) BOOL hasMediaSession;
@property(nonatomic, readonly) BOOL mediaSessionPlaying;
/// What the page told `navigator.mediaSession` ("" when it told nothing).
@property(nonatomic, readonly, copy) NSString* mediaSessionTitle;
@property(nonatomic, readonly, copy) NSString* mediaSessionArtist;
/// The page took a handler for the next / the previous track.
@property(nonatomic, readonly) BOOL mediaSessionCanGoNext;
@property(nonatomic, readonly) BOOL mediaSessionCanGoPrevious;
/// What the session follows is a video in the main frame's document that may go to Picture in Picture
/// (`-togglePictureInPicture` finds it): the player card offers it.
@property(nonatomic, readonly) BOOL mediaSessionHasVideo;
@property(nonatomic, readonly) BOOL isSecure;
@property(nonatomic, readonly) BOOL isEditableFocused;
/// The page's focus is a video or audio element, or a player holding one: the plain keys are its.
@property(nonatomic, readonly) BOOL isMediaFocused;
@property(nonatomic, readonly) BOOL isCapturingCamera;
@property(nonatomic, readonly) BOOL isCapturingMicrophone;
@property(nonatomic, readonly) BOOL isCapturingScreen;
/// The screen share this page runs, picked in the app (Chromium patch 0053): its id (0: none), kind (1 one of Dew's
/// pages, 2 a window, 3 a screen), the shared page's CEF identifier (kind 1) and whether another page can be shared
/// instead. The newest when it runs several. Told with DewStateFieldCapture.
@property(nonatomic, readonly) uint64_t screenShareID;
@property(nonatomic, readonly) NSInteger screenShareKind;
@property(nonatomic, readonly) NSInteger screenShareBrowser;
@property(nonatomic, readonly) BOOL screenShareCanSwitch;
/// Ends the page's screen shares (their tracks end).
- (void)stopScreenShare;
/// Shares the page of CEF browser `identifier` instead in the page's share (`screenShareCanSwitch`); NO when it can't.
- (BOOL)shareInsteadBrowser:(NSInteger)identifier;
@property(nonatomic, readonly, copy, nullable) NSString* contentMIMEType;
/// Content size reported by auto-resize (hosted extension popups), or the size Chrome lays out an extension's popup
/// window at (`chrome.windows.create` / `update` width and height, without its title bar); zero when unknown.
@property(nonatomic, readonly) NSSize autoSize;
@property(nonatomic, readonly) BOOL isVisible;
@property(nonatomic, readonly) BOOL isActive;
@property(nonatomic, readonly) BOOL isClosed;

- (void)loadURL:(NSURL*)url;
- (void)goBack;
- (void)goForward;
- (void)goToHistoryOffset:(NSInteger)offset;
- (void)navigationHistoryWithCompletion:(void (^)(NSArray<DewNavigationEntry*>* entries))completion;
/// The renderer processes the page's frames live in (its main frame's and each out-of-process iframe's), each once.
/// Frames that don't answer within half a second are left out; none when the browser has no page.
- (void)rendererProcessIDsWithCompletion:(void (^)(NSArray<NSNumber*>* pids))completion;
/// The main frame's renderer pid, tied to the main frame there is now; 0 until the page has told it (and once it's
/// freed or crashed).
@property(nonatomic, readonly) int mainRendererProcessID;
/// Ends a renderer process now (Task Manager's End process): only a child process of this app, never this one, and only
/// the one that started at `startTime` (`ri_proc_start_abstime`). The pages in it hear `ended-stuck`
/// (`RenderTermination.endedStuck`), not a crash. NO when it isn't that child, or it couldn't be ended.
+ (BOOL)endRendererProcess:(int)pid startTime:(uint64_t)startTime NS_SWIFT_NAME(endRendererProcess(_:startTime:));
- (void)reloadIgnoringCache:(BOOL)ignoringCache;
/// Patch 0054's login pop-up rule for this page, opened by a click on `openerURL`'s page: a click or key in it while it
/// shows another site gives that site storage access on the opener's site. The engine arms pop-up windows a click
/// opened by itself; Dew arms its own sign-in pop-up (an identity provider's page a click opened as a page). Once; no-op
/// without the patch.
- (void)watchAsLoginPopupOpenedFrom:(NSURL*)openerURL NS_SWIFT_NAME(watchAsLoginPopup(openedFrom:));
/// Loads the failed page again with its error kept until a document commits or the next failure replaces it (Chrome's
/// error page retry). Nothing without an error.
- (void)retryFailedLoad;
- (void)stopLoading;

/// While `window`'s shell slides (sidebar, focus mode, split screen, side panel), its pages' hidden ghost windows keep
/// their place when only their position changed, and move once when it's released: moving a child window on every
/// frame cost the slide's main thread a WindowServer round trip and a fenced commit. A size
/// change still moves at once, so the page renders at its new size; what waits is the screen position Chromium reports
/// for accessibility and pop-up anchors, for the slide's length. Never while VoiceOver or Switch Control runs.
+ (void)setGhostMovesHeld:(BOOL)held forWindow:(NSWindow*)window;

/// While `window` is brought forward from another desktop, its pages' hidden ghost windows are off it: macOS doesn't go to
/// the desktop of a window with a child window attached, and each page's ghost is one. A ghost on the desktop showing
/// (ordered in before it was attached) is ordered out too; one on the window's own desktop stays where it is, so Chromium
/// keeps showing its page. Let go, each ghost is attached again as when its page is shown (`updateGhostVisibility`), if
/// its page is still shown in `window`.
+ (void)setGhostsOff:(BOOL)off forWindow:(NSWindow*)window;

/// Live divider resizing (sidebar and Side Page dividers) for a browser host view: while active, `DewBrowser`
/// synchronizes Chromium resizes to rendered frames with exact geometry (holding position-only ghost-window moves and
/// surface captures meanwhile) and invokes `onReady` when the next exact shrink or flush can run. Ending flushes exact
/// geometry at once. Returns YES when `view` is a `DewBrowser` host view.
+ (BOOL)setDividerResizeActive:(BOOL)active
                   forHostView:(NSView*)view
                       onReady:(nullable void (^)(void))onReady
    NS_SWIFT_NAME(setDividerResize(_:for:onReady:));

/// Whether `view`'s `DewBrowser` can accept a divider-resize shrink now (ready for a frame or at the clipping
/// limit); YES for non-`DewBrowser` views. When NO, records a pending update so `onReady` runs once ready.
+ (BOOL)canApplyDividerResizeForHostView:(NSView*)view size:(NSSize)size
    NS_SWIFT_NAME(canApplyDividerResize(for:size:));

/// Visible pages render at full rate; hidden ones report document.hidden and are throttled.
- (void)setVisible:(BOOL)visible;
/// Makes this the profile's current browser (Chrome last-active browser; extension active tab).
- (void)activate;
- (void)focusContent;
- (void)setIgnoresMouseMoves:(BOOL)ignore;
/// A press on `view` (one inside the host view) reaches Chromium: it's one of Chromium's input views (the page's, docked
/// DevTools'), or inside one, and that view is shown. Chromium keeps the page's hidden for a page it counts hidden though
/// Dew shows it (a page shown while Dew's window was on another desktop, until its first click): AppKit then gives the
/// press to the view around it, and the page never gets it.
- (BOOL)pressReachesEngineOnView:(NSView*)view NS_SWIFT_NAME(pressReachesEngine(on:));

- (void)find:(NSString*)text forward:(BOOL)forward matchCase:(BOOL)matchCase findNext:(BOOL)findNext;
- (void)stopFindingClearSelection:(BOOL)clearSelection;
- (void)setZoomLevel:(double)level;
@property(nonatomic, readonly) BOOL supportsPageWidthFit;
@property(nonatomic, readonly) BOOL pageWidthFitVisible;
@property(nonatomic, readonly) NSSize pageWidthFitViewport;
@property(nonatomic, readonly) BOOL pageWidthFitGeometryInMotion;
- (BOOL)setPageWidthFitFactor:(double)factor;
/// The renderer samples at idle after the load. Width-query comparison is only needed on a fitted shrink.
- (void)samplePageWidthFitWithSize:(NSSize)size
                    expectedScale:(double)scale
                       actualWidth:(int)actualWidth
              previousFittedWidth:(int)previousWidth
                            fitted:(BOOL)fitted
                        completion:(void (^ _Nullable)(DewPageWidthFitReading, int, int, int, double, BOOL))completion
    NS_SWIFT_NAME(samplePageWidthFit(size:expectedScale:actualWidth:previousFittedWidth:fitted:completion:));
- (void)stopPageWidthFitObservation;
/// Chromium auto-resize (hosted extension popups): the page lays out between these sizes and reports the size it
/// wants in `autoSize`. Calling it again applies new bounds.
- (void)enableAutoResizeMin:(NSSize)min max:(NSSize)max;
/// The page's size while its view is in no window (an agent's page nobody is looking at): it takes it after the pass that
/// takes the view out of its window, and at once if it's out of one now. Zero: none (it keeps the size it last had).
- (void)setDetachedSize:(NSSize)size;
- (void)setAudioMuted:(BOOL)muted;
/// "play", "pause", "next" or "previous", asked of the frame whose media session is reported, for the document that
/// reported it (nothing happens when it just left). Next and previous only do something when the page took a handler.
- (void)mediaControl:(NSString*)action;

/// Evaluates `script` in the main frame's main world via CDP Runtime.evaluate (awaits promises).
/// Completion receives the JSON-encoded value (nil for undefined) or an error message.
- (void)evaluateJavaScript:(NSString*)script
               userGesture:(BOOL)userGesture
                completion:(void (^)(NSString* _Nullable json, NSString* _Nullable error))completion;
/// Reads the main frame's `PageLanguageSample` (its JSON) directly via renderer IPC (no DevTools session / V8 Inspector
/// attach) for the translator's offer. Completion receives nil if the browser/frame is unavailable.
- (void)sampleLanguageTextWithCompletion:(void (^)(NSString* _Nullable text))completion;
/// Installs a field script (with its optional prelude) in the main frame via renderer IPC so the helper retains
/// native-owned rebind callback handles and honors "Run without Dew".
- (void)installFieldScript:(NSString*)name
               preludeName:(NSString*)preludeName
             preludeSource:(NSString*)preludeSource
                    source:(NSString*)source
                completion:(void (^)(void))completion;
/// Probes the main frame's renderer-owned document-stream token for an unreported-form Dew Agent fill.
/// Completion receives nil when the frame is unavailable, "Run without Dew" is active, or the document stream reset.
- (void)probePasswordStreamWithCompletion:(void (^)(NSString* _Nullable streamToken))completion;
/// Delivers a password payload privately to the exact reporting frame matching `token` (or the main frame when
/// `token` is empty for an unreported-form Dew Agent fill), verifying `frameOrigin` and `pageOrigin` in the browser
/// process and stream/context ownership in the renderer helper — never relaying secrets via `window.postMessage`.
- (void)dispatchPasswordPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin
                         completion:(void (^)(NSString* _Nullable resultJSON))completion;
/// Delivers an autofill (address/card/list) payload privately to the exact registered frame matching `token`,
/// verifying committed security origin, document-stream nonce, and deadline in the renderer helper.
- (void)dispatchAutofillPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin;
/// Delivers a card autofill payload to the exact registered frame and invokes `completion(accepted, wrote, unanswered)`
/// reporting separately whether the target remained valid, whether at least one field matched and was written, and
/// whether a dispatched message timed out or lost its renderer without a reply.
- (void)dispatchAutofillPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin
                         completion:(void (^)(BOOL accepted, BOOL wrote, BOOL unanswered))completion;
/// Runs `script` in the main world of each of the page's frames whose URL `match` accepts (out-of-process frames too),
/// straight from the browser process (`CefFrame::ExecuteJavaScript`): no other frame's script sees it. Fire and forget;
/// returns how many frames it was sent to.
- (NSInteger)executeJavaScript:(NSString*)script inFramesMatching:(BOOL (^)(NSURL* url))match;
/// Raw DevTools protocol call on this page's target. `paramsJSON` may be nil.
- (void)executeDevToolsMethod:(NSString*)method
                   paramsJSON:(nullable NSString*)paramsJSON
                   completion:(void (^)(NSString* _Nullable resultJSON, NSString* _Nullable error))completion;
/// DevTools protocol events on that same session (once their domain is enabled), on the main thread. One handler per
/// browser; nil removes it.
- (void)setDevToolsEventHandler:(void (^_Nullable)(NSString* method, NSString* params))handler;
/// A raw protocol message for a flat session Dew attached to this page (`Target.attachToTarget` with `flatten`, sent
/// through `executeDevToolsMethod`), carrying its `sessionId`. NO when the page has no engine browser (yet, or any more).
- (BOOL)sendDevToolsMessage:(NSData*)json;
/// Every message on that session, and on the sessions it attaches (its frames and workers), goes to `handler` whole and
/// in order, on the main thread, and nowhere else (`dew cdp`'s clients). nil stops it.
- (void)routeDevToolsSession:(NSString*)sessionID handler:(void (^_Nullable)(NSData* message))handler;

- (void)showDevTools;
/// Chrome's own ⌥⌘J command (`IDC_DEV_TOOLS_CONSOLE`), run for this page: DevTools opens on its Console; an open one
/// comes forward on the panel it's on, as in Chrome.
- (void)showDevToolsConsole;
/// Chrome's own ⌥⌘I command (`IDC_DEV_TOOLS`), run for this page: DevTools opens, closes when docked, and comes forward
/// when it's a window of its own, as in Chrome.
- (void)toggleDevTools;
/// `view` is, or is inside, DevTools docked in this page's own window (patch 0057): its keys are DevTools', not the page's.
- (BOOL)dockedDevToolsContainsView:(NSView*)view;
/// DevTools is docked beside this page, in its host view.
@property(nonatomic, readonly) BOOL hasDockedDevTools;
/// Tests: the page's web contents and docked DevTools' views' frames in the host view (zero without them).
@property(nonatomic, readonly) NSRect pageContentFrame;
@property(nonatomic, readonly) NSRect dockedDevToolsFrame;
/// Tests: closes DevTools, docked or in its own window.
- (void)closeDevTools;
/// Tests: the side DevTools opens on next in this page's profile (Chrome's `currentDockState`).
- (BOOL)setDevToolsDockSide:(NSString*)side;
/// DevTools opened for this page from now on, by any way (⌥⌘I, ⌥⌘J, right-click › Inspect), is a window of its own,
/// never docked beside it (`ownWindow` YES), as Chrome's is for a pop-up window, or docks as any page's (NO). Applied
/// once the page has its engine browser; a DevTools already open stays as it is. NO when the engine can't (no update of
/// patch 0057).
- (BOOL)setDevToolsInOwnWindow:(BOOL)ownWindow;
- (void)printPage;
- (void)viewSource;
- (void)togglePictureInPicture;
/// Automatic Picture in Picture: floats the video heard now in the page's own document, drawn at least 100 x 100, and
/// never closes one. `entered`: it floats.
- (void)enterPictureInPictureAutomaticallyWithCompletion:(void (^)(BOOL entered))completion;
/// Closes the page's own Picture in Picture: a video's in any frame, and the main frame's Document Picture-in-Picture
/// window. Never opens one.
- (void)exitPictureInPicture;
- (void)exitFullscreen;
- (void)captureSnapshotWithCompletion:(void (^)(NSImage* _Nullable image))completion;
/// The page's last picture (a JPEG, 256 px wide at most) from the top color's captures, and the address it showed
/// then. Kept after a crash (a crashed page shows it behind frost); nil until a capture of a painted page.
@property(nonatomic, readonly, nullable) NSData* lastPictureData;
@property(nonatomic, readonly, nullable) NSURL* lastPictureURL;
/// Frees the hidden page in place, keeping its history and each entry's page state; it loads again once shown or on
/// -reloadIfDiscarded. NO when the framework lacks patch 0009 or the page refuses (shown, a navigation about to commit).
- (BOOL)discard;
/// Whether the page has a beforeunload handler, so it could ask the person before Dew leaves it (Chromium patch 0087):
/// 1 yes, 0 no, -1 the engine can't tell (no patch, the browser not created or closed).
@property(nonatomic, readonly) NSInteger beforeUnloadHandlerState;
/// Runs the page's beforeunload handlers without closing it (Chromium patch 0087). A page that asks the person sends a
/// beforeunload JS dialog first (not a reload); `done` then runs once, on the main thread, with the answer: YES to
/// leave, also when the page went away first. NO, and no `done`, when the engine can't ask (no patch, no live page, or
/// its handlers already running).
- (BOOL)askBeforeUnload:(void (^)(BOOL leave))done NS_SWIFT_NAME(askBeforeUnload(_:));
/// While on, the page draws <select> and other popups itself instead of a native menu (Chromium patch 0011): a popup
/// opened then shows in its screenshots and takes DevTools keys, and a click on a <select> doesn't wait in a native
/// menu's run loop. NO when the framework lacks the patch or the browser isn't created yet.
- (BOOL)setPopupsInPage:(BOOL)on;
/// The page's Annotated Page Content (Chromium patch 0012): Chromium's own page model from layout, every frame's,
/// out-of-process ones too, as a serialized `optimization_guide.proto.AnnotatedPageContent`. `flags`: 1 actionable
/// (geometry and what takes clicks), 2 now rather than at the page's next frame, 4 node ids only where they're needed.
/// NO (and no completion) when the framework lacks the patch or the browser isn't created yet.
- (BOOL)pageContentWithFlags:(int)flags
                  completion:(void (^)(NSData* _Nullable proto, double milliseconds, NSString* _Nullable error))completion;
- (void)reloadIfDiscarded;
- (void)close:(BOOL)force;

/// Test hook: the next context menu is not shown; the item titled `title` is chosen instead
/// (nil title == dismiss). The menu's item titles are recorded in debugInfo[@"lastContextMenu"].
- (void)setContextMenuTestAutoSelect:(nullable NSString*)title;
/// Test hook: asks the page to answer now (the "not responding" watch's question), as after a person's input.
- (void)testAskPageToAnswer;

/// Diagnostics for tests: number of subviews Chromium re-attached to the ghost window, ghost frame, etc.
- (NSDictionary<NSString*, id>*)debugInfo;
/// View + layer tree around the host view and inside the ghost window (diagnostics).
- (NSString*)viewTreeDump;
@end

@interface DewBrowser (ShownContextMenu)
/// Test hook: the page context menu being shown now, if any (a test closes the menu it opened).
+ (nullable NSMenu*)testShownContextMenu;
@end

/// Passkey autofill (Chromium patch 0067, DewPasskeys.mm).
@interface DewBrowser (DewPasskeys)
/// The person picked a passkey (`id` from `browser:offersPasskeys:otherDevice:`): the page's passkey autofill request
/// goes on with it (Dew's store asks for Touch ID). NO when the page has no request waiting (Chromium patch 0067).
- (BOOL)selectPasskey:(NSString*)credentialID;
/// "Use a phone or security key": the page's passkey autofill request becomes Dew's passkey card (patch 0029).
- (BOOL)usePasskeyFromAnotherDevice;
@end

NS_ASSUME_NONNULL_END
