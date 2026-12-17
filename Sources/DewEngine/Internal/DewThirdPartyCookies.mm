// Third-party cookies per site and the login pop-up rule (pending Chromium patch 0054).
//
// Third-party cookies stay off by default (Chrome's "Block third-party cookies"). With the patch's exports the engine
// can allow them on one site (Chrome's user bypass), give an embedded site its cookies on one top-level site for a while
// (a storage-access grant with Chromium's own lifetime), watch a login pop-up and write that grant on a click or key in
// it, and hear when a frame's requestStorageAccess() is refused without a prompt. Without the exports every call here is
// a no-op that says so, and nothing changes.

#import "DewInternal.h"

#include <dlfcn.h>

namespace {

using JsonDone = void (*)(void* context, const char* json);
using PopupGrantedFn = void (*)(int popupBrowserID, const char* embeddedSite, const char* topLevelSite);
using RefusedFn = void (*)(int browserID, const char* embeddedSite, const char* topLevelSite, int reason);

struct ThirdPartyCookieExports {
  int (*onSite)(const char*, int, const char*, int) = nullptr;
  int (*allowedOnSite)(const char*, int, const char*) = nullptr;
  bool (*sites)(const char*, int, void*, JsonDone) = nullptr;
  int (*revoke)(const char*, int, const char*, const char*) = nullptr;
  bool (*grants)(const char*, int, const char*, void*, JsonDone) = nullptr;
  int (*watchPopup)(int, const char*, int, PopupGrantedFn) = nullptr;
  int (*refused)(RefusedFn) = nullptr;
  bool all() const {
    return onSite && allowedOnSite && sites && revoke && grants && watchPopup && refused;
  }
};

const ThirdPartyCookieExports& Exports() {
  static const ThirdPartyCookieExports exports = [] {
    ThirdPartyCookieExports e;
    void* image = dew::FrameworkImage();
    if (!image) {
      return e;
    }
    e.onSite = reinterpret_cast<decltype(e.onSite)>(dlsym(image, "dew_third_party_cookies_on_site_v1"));
    e.allowedOnSite =
        reinterpret_cast<decltype(e.allowedOnSite)>(dlsym(image, "dew_third_party_cookies_on_site_allowed_v1"));
    e.sites = reinterpret_cast<decltype(e.sites)>(dlsym(image, "dew_third_party_cookies_sites_v1"));
    e.revoke = reinterpret_cast<decltype(e.revoke)>(dlsym(image, "dew_storage_access_revoke_v1"));
    e.grants = reinterpret_cast<decltype(e.grants)>(dlsym(image, "dew_storage_access_grants_v1"));
    e.watchPopup = reinterpret_cast<decltype(e.watchPopup)>(dlsym(image, "dew_watch_login_popup_v1"));
    e.refused = reinterpret_cast<decltype(e.refused)>(dlsym(image, "dew_storage_access_refused_v1"));
    if (!e.all()) {
      return ThirdPartyCookieExports();  // all or nothing: a partial set is an engine Dew doesn't know
    }
    return e;
  }();
  return exports;
}

/// How long a login pop-up's grant lasts: Chromium's former 3PCD pop-up heuristic's default (30 days), extended on the
/// next sign-in through a pop-up and never shortened.
constexpr int kLoginPopupGrantDays = 30;

/// Where an export finds a profile: a persistent profile by its folder, a private page's own off-the-record profile
/// through one of its pages (the engine keeps a context per private page, `ProfileKind.incognito(id:)`).
struct ProfileTarget {
  std::string path;
  int browserID = 0;
  bool valid() const { return !path.empty() || browserID > 0; }
};

void JsonCollected(void* context, const char* json) {
  std::string* out = static_cast<std::string*>(context);
  *out = json ? json : "";
}

NSArray* ParseJSONArray(const std::string& json) {
  NSData* data = [NSData dataWithBytes:json.data() length:json.size()];
  id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  return [parsed isKindOfClass:NSArray.class] ? parsed : @[];
}

void PopupGranted(int popupBrowserID, const char* embeddedSite, const char* topLevelSite) {
  NSString* embedded = embeddedSite ? @(embeddedSite) : nil;
  NSString* topLevel = topLevelSite ? @(topLevelSite) : nil;
  if (!embedded.length || !topLevel.length) {
    return;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    DewBrowser* popup = [[DewEngineCore current] browserForCefIdentifier:popupBrowserID];
    [popup onLoginPopupGrantedSite:embedded onSite:topLevel];
    DewBrowser* page = popup.opener ?: popup;
    [page onStorageAccessGrantedToSite:embedded onSite:topLevel];
  });
}

void StorageAccessRefused(int browserID, const char* embeddedSite, const char* topLevelSite, int reason) {
  NSString* embedded = embeddedSite ? @(embeddedSite) : nil;
  NSString* topLevel = topLevelSite ? @(topLevelSite) : nil;
  if (!embedded.length || !topLevel.length || browserID <= 0) {
    return;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [[[DewEngineCore current] browserForCefIdentifier:browserID] onStorageAccessRefusedForSite:embedded
                                                                                    onSite:topLevel
                                                                                    reason:reason];
  });
}

std::string WebURL(NSURL* url) {
  NSString* scheme = url.scheme.lowercaseString;
  if (!url.host.length || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) {
    return std::string();
  }
  return dew::ToStd(url.absoluteString);
}

}  // namespace

namespace dew {

bool ThirdPartyCookiesPerSiteSupported() {
  return Exports().all();
}

void InstallStorageAccessSignals() {
  static bool installed = false;
  if (installed || !Exports().all()) {
    return;
  }
  installed = Exports().refused(&StorageAccessRefused) == 1;
}

void WatchLoginPopup(int popupBrowserID, NSURL* openerURL) {
  const std::string opener = WebURL(openerURL);
  if (!Exports().all() || opener.empty() || popupBrowserID <= 0) {
    return;
  }
  Exports().watchPopup(popupBrowserID, opener.c_str(), kLoginPopupGrantDays, &PopupGranted);
}

}  // namespace dew

@implementation DewStorageAccessGrant
- (instancetype)initWithSite:(NSString*)site expires:(nullable NSDate*)expires {
  if ((self = [super init])) {
    _site = [site copy];
    _expires = expires;
  }
  return self;
}
@end

namespace {

ProfileTarget TargetFor(DewEngineCore* engine, DewProfileKind kind, NSString* _Nullable profileID) {
  ProfileTarget target;
  CefRefPtr<CefRequestContext> context = [engine existingRequestContextForKind:kind profileID:profileID];
  if (context && !dew::IsOffTheRecordCachePath(context->GetCachePath())) {
    target.path = context->GetCachePath().ToString();
  }
  if (target.path.empty()) {
    for (DewBrowser* b in [engine allBrowsers]) {
      if (!b.isClosed && b.cefBrowser && DewBrowserIsInProfile(b, kind, profileID)) {
        target.browserID = b.cefBrowser->GetIdentifier();
        break;
      }
    }
  }
  return target;
}

}  // namespace

@implementation DewEngineCore (ThirdPartyCookies)

- (BOOL)supportsThirdPartyCookiesPerSite {
  return dew::ThirdPartyCookiesPerSiteSupported();
}

- (BOOL)setThirdPartyCookies:(BOOL)allowed
                      onSite:(NSURL*)site
                     profile:(DewProfileKind)kind
                   profileID:(NSString*)profileID {
  const std::string url = WebURL(site);
  ProfileTarget target = TargetFor(self, kind, profileID);
  if (!Exports().all() || url.empty() || !target.valid()) {
    return NO;
  }
  const BOOL done = Exports().onSite(target.path.c_str(), target.browserID, url.c_str(), allowed ? 1 : 0) == 1;
  dew::Log("third-party cookies on a site: %s (%s)", allowed ? "allowed" : "reset", done ? "done" : "refused");
  return done;
}

- (BOOL)thirdPartyCookiesAllowedOnSite:(NSURL*)site profile:(DewProfileKind)kind profileID:(NSString*)profileID {
  const std::string url = WebURL(site);
  ProfileTarget target = TargetFor(self, kind, profileID);
  if (!Exports().all() || url.empty() || !target.valid()) {
    return NO;
  }
  return Exports().allowedOnSite(target.path.c_str(), target.browserID, url.c_str()) == 1;
}

- (NSArray<NSString*>*)thirdPartyCookieSitesForProfile:(DewProfileKind)kind profileID:(NSString*)profileID {
  ProfileTarget target = TargetFor(self, kind, profileID);
  std::string json;
  if (!Exports().all() || !target.valid() || !Exports().sites(target.path.c_str(), target.browserID, &json, &JsonCollected)) {
    return @[];
  }
  NSMutableArray<NSString*>* sites = [NSMutableArray array];
  for (id entry in ParseJSONArray(json)) {
    NSString* site = [entry isKindOfClass:NSDictionary.class] ? entry[@"site"] : nil;
    if ([site isKindOfClass:NSString.class] && site.length) {
      [sites addObject:site];
    }
  }
  return sites;
}

- (NSArray<DewStorageAccessGrant*>*)storageAccessGrantsOnSite:(NSURL*)site
                                                     profile:(DewProfileKind)kind
                                                   profileID:(NSString*)profileID {
  const std::string url = WebURL(site);
  ProfileTarget target = TargetFor(self, kind, profileID);
  std::string json;
  if (!Exports().all() || url.empty() || !target.valid() ||
      !Exports().grants(target.path.c_str(), target.browserID, url.c_str(), &json, &JsonCollected)) {
    return @[];
  }
  NSMutableArray<DewStorageAccessGrant*>* grants = [NSMutableArray array];
  for (id entry in ParseJSONArray(json)) {
    if (![entry isKindOfClass:NSDictionary.class]) {
      continue;
    }
    NSString* embedded = entry[@"site"];
    NSNumber* expires = entry[@"expires"];
    if (![embedded isKindOfClass:NSString.class] || !embedded.length) {
      continue;
    }
    NSDate* date = [expires isKindOfClass:NSNumber.class] && expires.doubleValue > 0
                       ? [NSDate dateWithTimeIntervalSince1970:expires.doubleValue]
                       : nil;
    [grants addObject:[[DewStorageAccessGrant alloc] initWithSite:embedded expires:date]];
  }
  return grants;
}

- (BOOL)revokeStorageAccessForSite:(NSString*)embeddedSite
                            onSite:(NSURL*)site
                           profile:(DewProfileKind)kind
                         profileID:(NSString*)profileID {
  const std::string url = WebURL(site);
  const std::string embedded = WebURL([NSURL URLWithString:embeddedSite]);
  ProfileTarget target = TargetFor(self, kind, profileID);
  if (!Exports().all() || url.empty() || embedded.empty() || !target.valid()) {
    return NO;
  }
  return Exports().revoke(target.path.c_str(), target.browserID, embedded.c_str(), url.c_str()) == 1;
}

@end
