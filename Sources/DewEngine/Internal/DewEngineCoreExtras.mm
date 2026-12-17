// DewEngineCore: activation tracking, content settings, profile data, async shutdown, startup self-check.
#import "DewInternal.h"
#include "DewQuitMarks.h"

#include <dlfcn.h>
#include <vector>

#include "include/cef_cookie.h"
#include "include/cef_parser.h"

using namespace dew;

@interface DewEngineCore (ExtrasPrivate)
@end

static NSMutableDictionary<NSString*, DewBrowser*>* CurrentBrowsers() {
  static NSMutableDictionary* d = [NSMutableDictionary dictionary];
  return d;
}

/// Chrome's last-active browser is tracked per profile. Every private page has an OTR profile of its own, so the
/// incognito ones are one group here (the previous private page resigns like any other page of a profile).
static NSString* ProfileKey(DewProfileKind kind, NSString* profileID) {
  if (kind == DewProfileKindIncognito) {
    return @"incognito";
  }
  return [NSString stringWithFormat:@"%ld:%@", (long)kind, profileID ?: @""];
}

namespace {

// Chrome's permission types for a getUserMedia request; none when it shares the screen (that prompt is always shown).
std::vector<cef_content_setting_types_t> DeviceSettingTypes(DewMediaKinds kinds) {
  std::vector<cef_content_setting_types_t> types;
  if (kinds & (DewMediaScreenVideo | DewMediaScreenAudio)) {
    return types;
  }
  if (kinds & DewMediaCamera) {
    types.push_back(CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA);
  }
  if (kinds & DewMediaMicrophone) {
    types.push_back(CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC);
  }
  return types;
}

DewMediaKinds DeviceKind(cef_content_setting_types_t type) {
  return type == CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA ? DewMediaCamera : DewMediaMicrophone;
}

bool IsOffTheRecordContext(CefRefPtr<CefRequestContext> context) {
  return !context->IsGlobal() && dew::IsOffTheRecordCachePath(context->GetCachePath());
}

// Camera / microphone settings changed by the app (Website settings), per profile and site (`MediaRevisionKey`): a
// prompt answered before such a change must not record over it (a change in another profile doesn't count).
NSMutableDictionary<NSString*, NSNumber*>* MediaSettingRevisions() {
  static NSMutableDictionary* revisions = [NSMutableDictionary dictionary];
  return revisions;
}

NSString* MediaProfileKey(DewProfileKind kind, NSString* profileID) {
  return [NSString stringWithFormat:@"%ld:%@", (long)kind, profileID ?: @""];
}

NSString* MediaRevisionKey(DewProfileKind kind, NSString* profileID, NSString* site) {
  return [NSString stringWithFormat:@"%@|%@", MediaProfileKey(kind, profileID), site];
}

// A host without "www." (camera / microphone settings of a site's row cover both).
NSString* MediaRowHost(NSURL* url) {
  NSString* host = url.host.lowercaseString;
  return [host hasPrefix:@"www."] ? [host substringFromIndex:4] : host;
}

}  // namespace

std::string dew::MediaSiteURL(NSURL* url) {
  NSString* scheme = url.scheme.lowercaseString;
  if ([scheme isEqualToString:@"blob"]) {
    return MediaSiteURL([NSURL URLWithString:url.resourceSpecifier]);  // blob:https://site/uuid: the site's origin
  }
  NSString* host = url.host.lowercaseString;
  if (host.length && [scheme isEqualToString:@"chrome-extension"]) {
    // An extension's own pages (its tab page, popup, side panel): Chrome keeps their camera / microphone for the
    // extension's origin, which its offscreen document then uses without a prompt of its own. Allowed this time only,
    // it lasts while a page of the extension is open (Chrome's one-time grants are per origin).
    return ToStd([NSString stringWithFormat:@"chrome-extension://%@/", host]);
  }
  if (!host.length || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) {
    return "";
  }
  if ([host containsString:@":"] && ![host hasPrefix:@"["]) {
    host = [NSString stringWithFormat:@"[%@]", host];  // IPv6 literal
  }
  NSString* port = url.port ? [NSString stringWithFormat:@":%@", url.port] : @"";
  return ToStd([NSString stringWithFormat:@"%@://%@%@/", scheme, host, port]);
}

@implementation DewEngineCore (Extras)

+ (BOOL)isGhostWindow:(NSWindow*)window {
  return DewIsGhostWindow(window);
}

+ (BOOL)asksExtensionPrompts {
  return DewEngineAsksExtensionPrompts();
}

+ (BOOL)showsNothingAfterInstalls {
  return DewEngineShowsNothingAfterInstalls();
}

+ (NSInteger)viewsDialogWindowsMade {
  return DewViewsDialogWindowsMade();
}

+ (BOOL)viewsDialogWatcherInstalled {
  return DewViewsDialogWatcherInstalled();
}

+ (NSInteger)unintendedGhostKeyCount {
  return DewUnintendedGhostKeyCount();
}

+ (void)setForeignLayoutBurstLimitForTesting:(NSInteger)limit {
  DewSetForeignLayoutBurstLimit(limit);
}

- (void)browserActivated:(DewBrowser*)browser {
  NSString* key = ProfileKey(browser.profileKind, browser.profileIdentifier);
  DewBrowser* previous = CurrentBrowsers()[key];
  if (previous && previous != browser) {
    [previous resignCurrent];
  }
  CurrentBrowsers()[key] = browser;
}

- (void)browserUnregistered:(DewBrowser*)browser {
  // A closed browser must not stay referenced here (it holds its request context: a private page's OTR profile
  // would never be released).
  NSString* key = ProfileKey(browser.profileKind, browser.profileIdentifier);
  if (CurrentBrowsers()[key] == browser) {
    [CurrentBrowsers() removeObjectForKey:key];
  }
}

// MARK: Self-check

- (NSArray<NSString*>*)selfCheckFailures {
  static NSArray* failures = nil;
  if (failures) {
    return failures;
  }
  NSMutableArray* f = [NSMutableArray array];
  // Private Chromium classes the ghost-window reparenting depends on (CEF 154 and 156).
  for (NSString* cls in @[ @"ViewsCompositorSuperview", @"WebContentsViewCocoa", @"RenderWidgetHostViewCocoa",
                           @"BridgedContentView", @"NativeWidgetMacNSWindow" ]) {
    if (!NSClassFromString(cls)) {
      [f addObject:[NSString stringWithFormat:@"missing class %@", cls]];
    }
  }
  Class delegateClass = NSClassFromString(@"ViewsNSWindowDelegate");
  if (!delegateClass || ![delegateClass instancesRespondToSelector:NSSelectorFromString(@"onWindowOrderChanged:")]) {
    [f addObject:@"ViewsNSWindowDelegate -onWindowOrderChanged: missing"];
  }
  failures = [f copy];
  return failures;
}

// MARK: Content settings

- (void)setContentSetting:(DewContentSetting)setting
                   origin:(NSURL*)origin
                    value:(DewContentSettingValue)value
                  profile:(DewProfileKind)kind
                profileID:(NSString*)profileID {
  [self writeContentSetting:setting origin:origin value:value ifCurrently:nil profile:kind profileID:profileID];
}

- (void)clearContentSetting:(DewContentSetting)setting
                     origin:(NSURL*)origin
                ifCurrently:(DewContentSettingValue)current
                    profile:(DewProfileKind)kind
                  profileID:(NSString*)profileID {
  [self writeContentSetting:setting
                     origin:origin
                      value:DewContentSettingValueDefault
                ifCurrently:@(current)
                    profile:kind
                  profileID:profileID];
}

- (void)forgetMediaSettingsOfExtension:(NSString*)identifier profile:(DewProfileKind)kind profileID:(NSString*)profileID {
  NSURL* origin = identifier.length ? [NSURL URLWithString:[NSString stringWithFormat:@"chrome-extension://%@/", identifier]] : nil;
  if (!origin || ![self existingRequestContextForKind:kind profileID:profileID]) {
    return;
  }
  Log("extensions: %s uninstalled: its camera / microphone answers cleared", identifier.UTF8String);
  for (DewContentSetting setting : {DewContentSettingCamera, DewContentSettingMicrophone}) {
    [self setContentSetting:setting origin:origin value:DewContentSettingValueDefault profile:kind profileID:profileID];
  }
}

// The app's settings for a site. Camera / microphone also reach the origins of that site that asked for them or were set
// in the profile (`mediaOrigins`): a row covers https://host and https://www.host, an answer may be on http or a port.
- (void)writeContentSetting:(DewContentSetting)setting
                     origin:(NSURL*)origin
                      value:(DewContentSettingValue)value
                ifCurrently:(NSNumber*)current
                    profile:(DewProfileKind)kind
                  profileID:(NSString*)profileID {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  BOOL media = setting == DewContentSettingCamera || setting == DewContentSettingMicrophone;
  NSMutableArray<NSURL*>* origins = [NSMutableArray arrayWithObject:origin];
  if (media) {
    [self noteMediaOrigin:MediaSiteURL(origin) profile:kind profileID:profileID];
  }
  NSSet<NSString*>* known = media ? [[self mediaOrigins][MediaProfileKey(kind, profileID)] copy] : nil;
  NSString* rowHost = MediaRowHost(origin);
  for (NSString* site in known) {
    NSURL* url = [NSURL URLWithString:site];
    if (url && [MediaRowHost(url) isEqualToString:rowHost] && MediaSiteURL(url) != MediaSiteURL(origin)) {
      [origins addObject:url];
    }
  }
  for (NSURL* o in origins) {
    std::string url = ToStd(o.absoluteString);
    NSString* site = media ? ToNS(MediaSiteURL(o)) : nil;
    if (site.length) {
      NSString* key = MediaRevisionKey(kind, profileID, site);
      MediaSettingRevisions()[key] = @(MediaSettingRevisions()[key].unsignedIntegerValue + 1);
    }
    if (!context || (current && context->GetContentSetting(url, url, DewCefContentSettingType(setting)) !=
                                    DewCefContentSettingValue((DewContentSettingValue)current.integerValue))) {
      continue;
    }
    context->SetContentSetting(url, url, DewCefContentSettingType(setting), DewCefContentSettingValue(value));
  }
}

- (void)reconcileContentSetting:(DewContentSetting)setting
                         origin:(NSURL*)origin
                          value:(DewContentSettingValue)value
                        profile:(DewProfileKind)kind
                      profileID:(NSString*)profileID {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  if (setting == DewContentSettingCamera || setting == DewContentSettingMicrophone) {
    [self noteMediaOrigin:MediaSiteURL(origin) profile:kind profileID:profileID];
  }
  std::string url = ToStd(origin.absoluteString);
  cef_content_setting_types_t type = DewCefContentSettingType(setting);
  if (!context || context->GetContentSetting(url, url, type) == DewCefContentSettingValue(value)) {
    return;
  }
  // A site row's "Ask me first" doesn't take back an Allow this time only (patch 0033): that answer is newer than the row
  // (an edit of the row ends it, through the editor), and writing "ask" would end it mid-visit, asking again on a call's
  // next getUserMedia. Allow and Never still go through (Never: Chrome ends the one-time grant).
  if ((value == DewContentSettingValueAsk || value == DewContentSettingValueDefault) &&
      [self contentSettingIsAllowedOnce:setting origin:origin profile:kind profileID:profileID]) {
    return;
  }
  context->SetContentSetting(url, url, type, DewCefContentSettingValue(value));
}

- (NSArray<NSURL*>*)mediaOriginURLsForProfile:(DewProfileKind)kind profileID:(NSString*)profileID {
  NSMutableArray<NSURL*>* urls = [NSMutableArray array];
  for (NSString* site in [[self mediaOrigins][MediaProfileKey(kind, profileID)] allObjects]) {
    if (NSURL* url = [NSURL URLWithString:site]) {
      [urls addObject:url];
    }
  }
  return urls;
}

- (BOOL)contentSettingIsAllowedOnce:(DewContentSetting)setting
                             origin:(NSURL*)origin
                            profile:(DewProfileKind)kind
                          profileID:(NSString*)profileID {
  if ((setting != DewContentSettingCamera && setting != DewContentSettingMicrophone) || !AllowOnceSupported()) {
    return NO;
  }
  DewMediaKinds media = setting == DewContentSettingCamera ? DewMediaCamera : DewMediaMicrophone;
  for (DewBrowser* b in [self allBrowsers]) {
    // Any page of the profile reaches its settings.
    if (!b.isClosed && DewBrowserIsInProfile(b, kind, profileID)) {
      return (MediaAllowedOnce(b.cefBrowser, ToStd(origin.absoluteString)) & media) != 0;
    }
  }
  return NO;
}

- (NSUInteger)mediaSettingRevisionForSite:(const std::string&)siteURL
                                  profile:(DewProfileKind)kind
                                profileID:(NSString*)profileID {
  return MediaSettingRevisions()[MediaRevisionKey(kind, profileID, ToNS(siteURL))].unsignedIntegerValue;
}

- (DewContentSettingValue)contentSetting:(DewContentSetting)setting
                                 origin:(NSURL*)origin
                                profile:(DewProfileKind)kind
                              profileID:(NSString*)profileID {
  std::string url = ToStd(origin.absoluteString);
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  switch (context ? context->GetContentSetting(url, url, DewCefContentSettingType(setting)) : CEF_CONTENT_SETTING_VALUE_DEFAULT) {
    case CEF_CONTENT_SETTING_VALUE_ALLOW: return DewContentSettingValueAllow;
    case CEF_CONTENT_SETTING_VALUE_BLOCK: return DewContentSettingValueBlock;
    case CEF_CONTENT_SETTING_VALUE_ASK: return DewContentSettingValueAsk;
    default: return DewContentSettingValueDefault;
  }
}

cef_content_setting_types_t DewCefContentSettingType(DewContentSetting setting) {
  switch (setting) {
    case DewContentSettingCamera: return CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA;
    case DewContentSettingMicrophone: return CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC;
    case DewContentSettingGeolocation: return CEF_CONTENT_SETTING_TYPE_GEOLOCATION;
    case DewContentSettingNotifications: return CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS;
    case DewContentSettingAutoplay: return CEF_CONTENT_SETTING_TYPE_AUTOPLAY;
    case DewContentSettingPopups: return CEF_CONTENT_SETTING_TYPE_POPUPS;
    case DewContentSettingAds: return CEF_CONTENT_SETTING_TYPE_ADS;
    case DewContentSettingJavaScript: return CEF_CONTENT_SETTING_TYPE_JAVASCRIPT;
    case DewContentSettingClipboard: return CEF_CONTENT_SETTING_TYPE_CLIPBOARD_READ_WRITE;
    case DewContentSettingScreenCapture: return CEF_CONTENT_SETTING_TYPE_DISPLAY_CAPTURE;
    case DewContentSettingSignInPrompts: return CEF_CONTENT_SETTING_TYPE_FEDERATED_IDENTITY_API;
  }
  return CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS;
}

cef_content_setting_values_t DewCefContentSettingValue(DewContentSettingValue value) {
  return value == DewContentSettingValueAllow   ? CEF_CONTENT_SETTING_VALUE_ALLOW
         : value == DewContentSettingValueBlock ? CEF_CONTENT_SETTING_VALUE_BLOCK
         : value == DewContentSettingValueAsk   ? CEF_CONTENT_SETTING_VALUE_ASK
                                               : CEF_CONTENT_SETTING_VALUE_DEFAULT;
}

// MARK: Camera / microphone permissions

- (DewMediaKinds)mediaKinds:(DewMediaKinds)kinds
                    setTo:(DewContentSettingValue)value
                  siteURL:(const std::string&)siteURL
                  context:(CefRefPtr<CefRequestContext>)context {
  DewMediaKinds matching = 0;
  if (!context || siteURL.empty()) {
    return matching;
  }
  for (cef_content_setting_types_t type : DeviceSettingTypes(kinds)) {
    if (context->GetContentSetting(siteURL, siteURL, type) == DewCefContentSettingValue(value)) {
      matching |= DeviceKind(type);
    }
  }
  return matching;
}

- (void)recordMediaDecision:(BOOL)allowed
                      kinds:(DewMediaKinds)kinds
                    siteURL:(const std::string&)siteURL
                    context:(CefRefPtr<CefRequestContext>)context
                   remember:(BOOL)remember
                    profile:(DewProfileKind)kind
                  profileID:(NSString*)profileID {
  std::vector<cef_content_setting_types_t> types = DeviceSettingTypes(kinds);
  if (!context || siteURL.empty() || types.empty() || (!allowed && !remember)) {
    return;
  }
  for (cef_content_setting_types_t type : types) {
    context->SetContentSetting(siteURL, siteURL, type,
                               allowed ? CEF_CONTENT_SETTING_VALUE_ALLOW : CEF_CONTENT_SETTING_VALUE_BLOCK);
  }
  [self noteMediaOrigin:siteURL profile:kind profileID:profileID];
  Log("media permission %s: camera=%d microphone=%d %s", LogAddress(IsOffTheRecordContext(context), siteURL).c_str(),
      (kinds & DewMediaCamera) != 0, (kinds & DewMediaMicrophone) != 0, allowed ? "allowed" : "blocked");
}

// Origins that asked for the camera / microphone or had them set, per profile (`MediaProfileKey`): any of them may hold
// a setting of its own. Never dropped while the profile lives (a reset of one kind leaves the other's); persistent
// profiles' are saved (Chrome keeps their settings across launches), private ones' go with their context.
// Read from the open account's profiles folder when first asked for (`forgetMediaOrigins` at a switch).
static NSMutableDictionary<NSString*, NSMutableSet<NSString*>*>* g_mediaOrigins;

- (void)forgetMediaOrigins {
  g_mediaOrigins = nil;
}

- (NSMutableDictionary<NSString*, NSMutableSet<NSString*>*>*)mediaOrigins {
  if (![self accountFilesPath]) {
    return [NSMutableDictionary dictionary];  // no account open: nothing read, nothing kept
  }
  NSMutableDictionary<NSString*, NSMutableSet<NSString*>*>* __strong& origins = g_mediaOrigins;
  if (!origins) {
    origins = [NSMutableDictionary dictionary];
    NSDictionary* saved = [NSDictionary dictionaryWithContentsOfURL:[self mediaOriginsFile]];
    for (NSString* key in saved) {
      if ([key isKindOfClass:NSString.class] && [saved[key] isKindOfClass:NSArray.class]) {
        origins[key] = [NSMutableSet setWithArray:saved[key]];
      }
    }
  }
  return origins;
}

- (NSURL*)mediaOriginsFile {
  NSString* files = [self accountFilesPath];
  return files ? [NSURL fileURLWithPath:[files stringByAppendingPathComponent:@"dew-media-origins.plist"]] : nil;
}

- (void)noteMediaOrigin:(const std::string&)siteURL profile:(DewProfileKind)kind profileID:(NSString*)profileID {
  NSString* site = ToNS(siteURL);
  NSString* key = MediaProfileKey(kind, profileID);
  NSMutableDictionary<NSString*, NSMutableSet<NSString*>*>* origins = [self mediaOrigins];
  if (!site.length || [origins[key] containsObject:site]) {
    return;
  }
  origins[key] = origins[key] ?: [NSMutableSet set];
  [origins[key] addObject:site];
  if (kind != DewProfileKindIncognito) {
    [self saveMediaOrigins];
  }
}

- (void)saveMediaOrigins {
  NSString* privatePrefix = MediaProfileKey(DewProfileKindIncognito, nil);
  NSMutableDictionary<NSString*, NSArray<NSString*>*>* saved = [NSMutableDictionary dictionary];
  [[self mediaOrigins] enumerateKeysAndObjectsUsingBlock:^(NSString* key, NSMutableSet<NSString*>* origins, BOOL*) {
    if (origins.count && ![key hasPrefix:privatePrefix]) {
      saved[key] = [origins.allObjects sortedArrayUsingSelector:@selector(compare:)];
    }
  }];
  if (NSURL* file = [self mediaOriginsFile]) {
    [saved writeToURL:file error:nil];
  }
}

- (void)forgetMediaOriginsOfPrivateProfile:(NSString*)profileID {
  [[self mediaOrigins] removeObjectForKey:MediaProfileKey(DewProfileKindIncognito, profileID)];
}

// MARK: Browsing data

namespace {

void FlushCookieManager(CefRefPtr<CefCookieManager> manager, void (^done)(BOOL)) {
  class Flushed : public CefCompletionCallback {
   public:
    explicit Flushed(void (^done)(BOOL)) : done_(done) {}
    void OnComplete() override {
      void (^done)(BOOL) = done_;
      dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
    }

   private:
    void (^done_)(BOOL);
    IMPLEMENT_REFCOUNTING(Flushed);
  };
  if (!manager->FlushStore(new Flushed(done))) {
    done(NO);
  }
}

using WebsiteDataClearDone = void (*)(void*, bool, bool);
using WebsiteDataClearFn = bool (*)(const char*, void*, WebsiteDataClearDone);
using WebsiteDataClearSitesFn = bool (*)(const char*, const char* const*, size_t, void*, WebsiteDataClearDone);
using WebsiteDataListFn = bool (*)(const char*, void*, void (*)(void*, const char*));
typedef void (^WebsiteDataClearCompletion)(DewWebsiteDataClearResult);
typedef void (^WebsiteDataListCompletion)(NSString*);

WebsiteDataClearFn NativeWebsiteDataClear() {
  static const auto clear = [] {
    void* image = FrameworkImage();
    return image ? reinterpret_cast<WebsiteDataClearFn>(dew::EngineExport(image, "clear_website_data_v1")) : nullptr;
  }();
  return clear;
}

void NativeWebsiteDataCleared(void* callback, bool allCleared, bool cookiesCleared) {
  WebsiteDataClearCompletion done = (__bridge_transfer WebsiteDataClearCompletion)callback;
  const auto result = allCleared ? DewWebsiteDataClearResultCleared
                                 : cookiesCleared ? DewWebsiteDataClearResultPartial : DewWebsiteDataClearResultFailed;
  dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
}

void NativeWebsiteDataListed(void* callback, const char* json) {
  WebsiteDataListCompletion done = (__bridge_transfer WebsiteDataListCompletion)callback;
  NSString* result = json ? [NSString stringWithUTF8String:json] : nil;
  dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
}

NSString* WebsiteDataParams(NSString* origin) {
  NSData* json = [NSJSONSerialization dataWithJSONObject:@{@"origin": origin, @"storageTypes": @"all"} options:0 error:nil];
  return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
}

// Pending patch 0024: Chromium's HSTS answer for a host in a profile.
using HSTSActiveDone = void (*)(void*, bool);
using HSTSActiveFn = bool (*)(const char*, const char*, void*, HSTSActiveDone);

void NativeHSTSAnswered(void* callback, bool active) {
  void (^done)(BOOL) = (__bridge_transfer void (^)(BOOL))callback;
  dispatch_async(dispatch_get_main_queue(), ^{ done(active); });
}

NSString* WebOrigin(NSString* address) {
  CefURLParts parts;
  if (!CefParseURL(ToStd(address), parts)) {
    return nil;
  }
  NSString* scheme = ToNS(CefString(&parts.scheme));
  if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
    return nil;
  }
  return ToNS(CefString(&parts.origin));
}

}  // namespace

- (void)clearCookiesForProfile:(DewProfileKind)kind
                     profileID:(NSString*)profileID
                    completion:(void (^)(BOOL cleared))completion {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  class Deleted : public CefDeleteCookiesCallback {
   public:
    Deleted(CefRefPtr<CefCookieManager> manager, void (^done)(BOOL)) : manager_(manager), done_(done) {}
    void OnComplete(int count) override {
      // Flush the same manager, even if another account's profile has opened in the meantime.
      if (count < 0) {
        done_(NO);
      } else {
        FlushCookieManager(manager_, done_);
      }
    }

   private:
    CefRefPtr<CefCookieManager> manager_;
    void (^done_)(BOOL);
    IMPLEMENT_REFCOUNTING(Deleted);
  };
  if (!manager || !manager->DeleteCookies(CefString(), CefString(), new Deleted(manager, completion))) {
    completion(NO);
  }
}

- (void)clearWebsiteDataForProfile:(DewProfileKind)kind
                         profileID:(NSString*)profileID
                        completion:(WebsiteDataClearCompletion)completion {
  auto clear = NativeWebsiteDataClear();
  if (!clear) {
    [self clearBrowsingDataImpl:kind
                      profileID:profileID
                     completion:^(BOOL cookiesCleared) {
                       completion(cookiesCleared ? DewWebsiteDataClearResultPartial : DewWebsiteDataClearResultFailed);
                     }];
    return;
  }
  [self withWebsiteDataProfile:kind profileID:profileID run:^(CefRefPtr<CefRequestContext> context) {
    const std::string path = context->GetCachePath().ToString();
    void* callback = (__bridge_retained void*)[completion copy];
    if (!clear(path.c_str(), callback, &NativeWebsiteDataCleared)) {
      NativeWebsiteDataCleared(callback, false, false);
    }
  } unavailable:^{ completion(DewWebsiteDataClearResultFailed); }];
}

- (void)websiteDataForProfile:(DewProfileKind)kind
                    profileID:(NSString*)profileID
                   completion:(WebsiteDataListCompletion)completion {
  static const auto list = reinterpret_cast<WebsiteDataListFn>(
      dew::EngineExport(FrameworkImage(), "list_website_data_v1"));
  if (!list) {
    completion(nil);
    return;
  }
  [self withWebsiteDataProfile:kind profileID:profileID run:^(CefRefPtr<CefRequestContext> context) {
    const std::string path = context->GetCachePath().ToString();
    // Keep the original profile alive until its asynchronous storage reads finish.
    WebsiteDataListCompletion done = ^(NSString* json) {
      (void)context;
      completion(json);
    };
    void* callback = (__bridge_retained void*)[done copy];
    if (!list(path.c_str(), callback, &NativeWebsiteDataListed)) {
      NativeWebsiteDataListed(callback, nullptr);
    }
  } unavailable:^{ completion(nil); }];
}

+ (BOOL)screenSharePickerSupported {
  return dew::DisplayCaptureSupported();
}

+ (BOOL)strictCertificateErrorsSupported {
  static const bool supported = dew::EngineExport(FrameworkImage(), "certificate_error_is_strict_v1") != nullptr &&
                                dew::EngineExport(FrameworkImage(), "hsts_active_v1") != nullptr;
  return supported;
}

- (void)hstsActiveForHost:(NSString*)host
                  profile:(DewProfileKind)kind
                profileID:(NSString*)profileID
               completion:(void (^)(BOOL active))completion {
  static const auto ask = reinterpret_cast<HSTSActiveFn>(dew::EngineExport(FrameworkImage(), "hsts_active_v1"));
  if (!ask || host.length == 0) {
    completion(NO);
    return;
  }
  // A private profile has no path: the engine answers from the preload list only (as for a profile not loaded).
  CefRefPtr<CefRequestContext> context =
      kind == DewProfileKindIncognito ? nullptr : [self existingRequestContextForKind:kind profileID:profileID];
  const std::string path = context ? context->GetCachePath().ToString() : std::string();
  void* callback = (__bridge_retained void*)[completion copy];
  if (!ask(path.c_str(), host.UTF8String, callback, &NativeHSTSAnswered)) {
    NativeHSTSAnswered(callback, false);
  }
}

// Await the selected profile, holding its context even if the account changes.
- (void)withWebsiteDataProfile:(DewProfileKind)kind
                     profileID:(NSString*)profileID
                           run:(void (^)(CefRefPtr<CefRequestContext>))run
                   unavailable:(void (^)(void))unavailable {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  if (!context || kind == DewProfileKindIncognito) {
    unavailable();
    return;
  }
  __block BOOL waiting = YES;
  [self whenProfileReady:kind profileID:profileID run:^{
    if (!waiting) {
      return;
    }
    waiting = NO;
    run(context);
  }];
  // Account teardown can discard a queued readiness block. No work starts after this deadline.
  if (waiting) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      if (waiting) {
        waiting = NO;
        unavailable();
      }
    });
  }
}

// The stock engine can clear cookies and HTTP cache. Its only bulk storage fallback is the shared profile's
// open origins, so settings always report partial coverage when this path succeeds.
- (void)clearBrowsingDataImpl:(DewProfileKind)kind
                    profileID:(NSString*)profileID
                   completion:(void (^)(BOOL cookiesCleared))completion {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  if (!context) {
    completion(NO);
    return;
  }
  dispatch_group_t steps = dispatch_group_create();
  __block BOOL cookiesCleared = NO;
  dispatch_group_enter(steps);
  [self clearCookiesForProfile:kind
                     profileID:profileID
                    completion:^(BOOL success) {
                      cookiesCleared = success;
                      dispatch_group_leave(steps);
                    }];
  class CacheCleared : public CefCompletionCallback {
   public:
    explicit CacheCleared(dispatch_group_t steps) : steps_(steps) {}
    void OnComplete() override { dispatch_group_leave(steps_); }

   private:
    dispatch_group_t steps_;
    IMPLEMENT_REFCOUNTING(CacheCleared);
  };
  dispatch_group_enter(steps);
  context->ClearHttpCache(new CacheCleared(steps));

  if (kind == DewProfileKindShared) {
    NSMutableSet<NSString*>* origins = [NSMutableSet set];
    DewBrowser* page = nil;
    for (DewBrowser* browser in [self allBrowsers]) {
      if (!DewBrowserIsInProfile(browser, kind, profileID) || browser.isInternal || !browser.cefBrowser) {
        continue;
      }
      NSString* origin = WebOrigin(browser.url.absoluteString);
      if (origin.length) {
        [origins addObject:origin];
        page = browser;
      }
    }
    for (NSString* origin in origins) {
      [page executeDevToolsMethod:@"Storage.clearDataForOrigin" paramsJSON:WebsiteDataParams(origin)
                      completion:^(NSString*, NSString*){}];
    }
  }
  dispatch_group_notify(steps, dispatch_get_main_queue(), ^{ completion(cookiesCleared); });
}

- (void)deleteWebsiteDataForSites:(NSArray<NSString*>*)sites
                         profile:(DewProfileKind)kind
                       profileID:(NSString*)profileID
                      completion:(WebsiteDataClearCompletion)completion {
  if (!sites.count) {
    completion(DewWebsiteDataClearResultFailed);
    return;
  }
  static const auto clear = reinterpret_cast<WebsiteDataClearSitesFn>(
      dew::EngineExport(FrameworkImage(), "clear_sites_website_data_v1"));
  if (clear) {
    [self withWebsiteDataProfile:kind profileID:profileID run:^(CefRefPtr<CefRequestContext> context) {
      std::vector<std::string> names;
      names.reserve(sites.count);
      for (NSString* site in sites) {
        names.push_back(ToStd(site.lowercaseString));
      }
      std::vector<const char*> keys;
      keys.reserve(names.size());
      for (const auto& name : names) {
        keys.push_back(name.c_str());
      }
      const std::string path = context->GetCachePath().ToString();
      void* callback = (__bridge_retained void*)[completion copy];
      if (!clear(path.c_str(), keys.data(), keys.size(), callback, &NativeWebsiteDataCleared)) {
        WebsiteDataClearCompletion fallback = (__bridge_transfer WebsiteDataClearCompletion)callback;
        // The page's Settings can ask for a single hostname that is not a native site key.
        [self deleteWebsiteDataWithDevToolsForSites:sites profile:kind profileID:profileID completion:fallback];
      }
    } unavailable:^{ completion(DewWebsiteDataClearResultFailed); }];
    return;
  }
  [self deleteWebsiteDataWithDevToolsForSites:sites profile:kind profileID:profileID completion:completion];
}

- (void)deleteWebsiteDataWithDevToolsForSites:(NSArray<NSString*>*)sites
                                     profile:(DewProfileKind)kind
                                   profileID:(NSString*)profileID
                                  completion:(WebsiteDataClearCompletion)completion {
  NSMutableSet<NSString*>* wanted = [NSMutableSet set];
  for (NSString* site in sites) {
    [wanted addObject:site.lowercaseString];
  }
  NSMutableSet<NSString*>* origins = [NSMutableSet set];
  for (NSString* site in wanted) {
    for (NSString* candidate in @[site, [@"www." stringByAppendingString:site]]) {
      for (NSString* scheme in @[@"http://", @"https://"]) {
        NSString* origin = WebOrigin([scheme stringByAppendingString:candidate]);
        if (origin.length) {
          [origins addObject:origin];
        }
      }
    }
  }
  DewBrowser* page = nil;
  for (DewBrowser* browser in [self allBrowsers]) {
    if (DewBrowserIsInProfile(browser, kind, profileID) && !browser.isInternal && browser.cefBrowser) {
      page = browser;
      break;
    }
  }
  dispatch_group_t steps = dispatch_group_create();
  if (page) {
    for (NSString* origin in origins) {
      dispatch_group_enter(steps);
      [page executeDevToolsMethod:@"Storage.clearDataForOrigin" paramsJSON:WebsiteDataParams(origin)
                      completion:^(NSString* result, NSString* error) {
                        dispatch_group_leave(steps);
                      }];
    }
  }

  class Visitor : public CefCookieVisitor {
   public:
    Visitor(NSSet<NSString*>* sites, void (^done)(void)) : sites_(sites), done_(done) {}
    ~Visitor() override { dispatch_async(dispatch_get_main_queue(), done_); }
    bool Visit(const CefCookie& cookie, int, int, bool& deleteCookie) override {
      NSString* domain = [ToNS(CefString(&cookie.domain)).lowercaseString
          stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"."]];
      for (NSString* site in sites_) {
        if ([domain isEqualToString:site] || [domain hasSuffix:[@"." stringByAppendingString:site]]) {
          deleteCookie = true;
          break;
        }
      }
      return true;
    }

   private:
    NSSet<NSString*>* sites_;
    void (^done_)(void);
    IMPLEMENT_REFCOUNTING(Visitor);
  };

  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  CefRefPtr<CefCookieManager> cookies = context ? context->GetCookieManager(nullptr) : nullptr;
  __block BOOL cookiesCleared = NO;
  __block BOOL visiting = NO;
  dispatch_group_enter(steps);
  visiting = cookies && cookies->VisitAllCookies(new Visitor(wanted, ^{
    // Refusal also releases the visitor.
    if (visiting) {
      FlushCookieManager(cookies, ^(BOOL success) {
        cookiesCleared = success;
        dispatch_group_leave(steps);
      });
    }
  }));
  if (!visiting) {
    dispatch_group_leave(steps);
  }
  dispatch_group_notify(steps, dispatch_get_main_queue(), ^{
    completion(cookiesCleared ? DewWebsiteDataClearResultPartial : DewWebsiteDataClearResultFailed);
  });
}

- (void)deleteProfileData:(DewProfileKind)kind profileID:(NSString*)profileID completion:(void (^)(void))completion {
  if (kind == DewProfileKindShared) {
    [self clearBrowsingDataImpl:kind profileID:nil completion:^(BOOL) { completion(); }];
    return;
  }
  for (DewBrowser* b in [self allBrowsers]) {
    if (DewBrowserIsInProfile(b, kind, profileID)) {
      [b close:YES];
    }
  }
  if (kind == DewProfileKindIncognito) {
    completion();  // its context is released once those browsers are gone
    return;
  }
  // Cookies and cache now; the whole folder (site storage too) at the next launch.
  __weak DewEngineCore* weakSelf = self;
  [self clearBrowsingDataImpl:kind
                    profileID:profileID
                   completion:^(BOOL) {
                     [weakSelf setProfileFolder:profileID deleted:YES];
                     completion();
                   }];
}

// MARK: Async shutdown

- (void)shutdownWithCompletion:(void (^)(void))completion {
  if (self.isShutDown) {
    completion();
    return;
  }
  dew::QuitMark("engine.shutdownStart");
  // Dispatch browser closes immediately instead of waiting a full drain slice first; keep finalization async so
  // callers (including a second shutdown request) never block synchronously in CefShutdown before returning.
  (void)[self shutdownStepQuiescent];
  // Same steps as -shutdown, but Chromium is pumped by the normal run loop (terminateLater / async callers).
  const double deadline = NowMs() + 6000;
  __weak DewEngineCore* weakSelf = self;
  __block void (^poll)(void);
  void (^pollBlock)(void) = ^{
    DewEngineCore* s = weakSelf;
    if (!s || s.isShutDown) {  // idempotent: a second caller (or the willTerminate safety net) already finished
      completion();
      poll = nil;
      return;
    }
    // Under NSTerminateLater AppKit runs NSModalPanelRunLoopMode; Chromium closes widgets with
    // -performSelector:afterDelay: (default mode), so pump the default mode too and stop as soon as quiescent.
    const BOOL ready = [s shutdownStepQuiescent] || NowMs() > deadline || PumpDrainUntil(0.015, ^bool {
      return [s shutdownStepQuiescent] || NowMs() > deadline;
    });
    if (ready || NowMs() > deadline) {
      dew::QuitMark("engine.closingDone");
      [s shutdownFinish];
      completion();
      poll = nil;
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_MSEC), dispatch_get_main_queue(), poll);
  };
  poll = pollBlock;
  dispatch_async(dispatch_get_main_queue(), poll);
}

// MARK: Browser-level DevTools

- (BOOL)hasBrowserPipe {
  return BrowserPipe::Get()->IsReady();
}

- (void)browserDevToolsMethod:(NSString*)method
                   paramsJSON:(NSString*)paramsJSON
                    sessionID:(NSString*)sessionID
                   completion:(void (^)(NSString*, NSString*))completion {
  void (^done)(NSString*, NSString*) = [completion copy];
  BrowserPipe::Get()->Send(ToStd(method), ToStd(paramsJSON), ToStd(sessionID), [done](bool ok, const std::string& json) {
    NSString* s = [[NSString alloc] initWithBytes:json.data() length:json.size() encoding:NSUTF8StringEncoding];
    if (ok) {
      done(s, nil);
    } else {
      done(nil, s ?: @"error");
    }
  });
}

@end
