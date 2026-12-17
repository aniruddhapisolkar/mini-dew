// Chromium's own pages fail to open in Dew, all but the few it needs.
//
// Every profile's URL blocklist is `chrome://*` and `chrome-untrusted://*` (`policy.url_blocklist`, written by Dew as a
// plain preference, so no policy and nothing "managed"), with the pages Dew keeps in its allow-list
// (`policy.url_allowlist`): a navigation to any other fails like any other (ERR_BLOCKED_BY_ADMINISTRATOR): Chromium's
// error page at its address, a real history entry, the page before it unloaded, Dew's card over it. That covers pages
// a later Chromium adds, and pages that don't exist.
//
// A few addresses never reach Chromium as they are, from Dew's own loads (`-[DewBrowser loadURL:]`, browser creation)
// or a tab Chrome makes: they open the stand-in `chrome://dew-blocked/?<the address>` instead, which fails the same
// way, and the browser reports the address as it was (`DewBlockedPageShownURL`):
// - a `chrome-untrusted://` page: Chromium builds a page's controller when its navigation starts, before the blocklist
//   is asked, and lens-overlay aborts the browser right there;
// - Chromium's commands (crash, kill, hang, quit…): Chromium refuses them itself once they're blocked, but silently,
//   with the address over the page before; through the stand-in they fail like a page;
// - `chrome://print` as a page (it's allowed only for print preview's sheet), and `devtools://` (Dew's DevTools opens
//   its own way).
//
// Header-only and Foundation-only, so DewEngineTests checks it without CEF, and Swift (E2E) reads the same lists.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The net error a blocked page fails with (net::ERR_BLOCKED_BY_ADMINISTRATOR): Dew's card for it says "Dew can't open
/// this page…" (`ErrorPageContent`), in a mini-window too, and nothing retries it (`ErrorAutoRetry`).
static const int DewBlockedPageNetError = -22;

/// The pages that aborted (or froze) Dew when opened, each as `scheme://host` (lowercase, no path). Blocked like every
/// Chromium page; kept as a list for the E2E that opens each.
static inline NSArray<NSString*>* DewBlockedEnginePageAddresses(void) {
  static NSArray<NSString*>* list;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    list = @[
      // Abort the browser process (Chromium fatal check), CEF 154 and 156: each expects its Chrome dialog.
      @"chrome://history-sync-optin",
      @"chrome://managed-user-profile-notice",
      @"chrome://profile-customization",
      @"chrome://shopping-insights-side-panel.top-chrome",
      @"chrome://signin-dice-web-intercept.top-chrome",
      @"chrome://signout-confirmation",
      @"chrome://sync-confirmation",
      @"chrome://unexportable-keys-internals",
      @"chrome-untrusted://lens-overlay",
      // Froze Dew once (54 minutes, Bluetooth devices nearby).
      @"chrome://bluetooth-internals",
    ];
  });
  return list;
}

/// The profiles' URL blocklist (`policy.url_blocklist`, Chromium's URLBlocklist filter format): every Chromium page.
static inline NSArray<NSString*>* DewEngineURLBlocklist(void) {
  return @[ @"chrome://*", @"chrome-untrusted://*" ];
}

/// The profiles' URL allow-list (`policy.url_allowlist`): a host here beats the blocklist's wildcard (a longer host),
/// its subpages and queries too.
/// - `chrome://extensions`: `dew://extensions` (`EnginePages`), the engine's own extension management, and an
///   extension's embedded options (`chrome://extensions/?options=<id>`);
/// - `chrome://print` and `chrome-untrusted://print`: print preview's sheet and its preview frame (with only the first,
///   it stays at "Loading preview…").
/// Chromium's open-source notices (`chrome://credits`, `chrome://license`) fail like the rest: Dew shows them, with its
/// own, at `dew://acknowledgements`.
static inline NSArray<NSString*>* DewEngineURLAllowlist(void) {
  return @[ @"chrome://extensions", @"chrome://print", @"chrome-untrusted://print" ];
}

/// Chromium's command hosts (156: `ChromeDebugURLs()`, `ExtensionTabUtil::IsKillURL`, CEF's `ignore`): crash, kill,
/// hang, quit and the rest, their subpaths too.
static inline NSSet<NSString*>* DewEngineCommandHosts(void) {
  static NSSet<NSString*>* hosts;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    hosts = [NSSet setWithArray:@[
      @"badcastcrash", @"blink-oom", @"checkcrash", @"crash", @"crashdump", @"delayeduithreadhang", @"gpu-java-crash",
      @"gpuclean", @"gpucrash", @"gpuhang", @"hang", @"heapcorruptioncrash", @"ignore", @"inducebrowsercrashforrealz",
      @"inducebrowserdcheckforrealz", @"inducebrowserheapcorruption", @"kill", @"memory-exhaust",
      @"memory-pressure-critical", @"memory-pressure-moderate", @"quit", @"restart", @"shorthang", @"uithreadhang",
      @"v8-oom", @"webuijserror",
    ]];
  });
  return hosts;
}

static NSString* const DewBlockedPageStandInHost = @"dew-blocked";

/// The host Chromium reads in what follows a standard scheme's colon (`//kill/x`, `/kill`, `kill`, `\\kill`,
/// `//user:pass@kill:80/`): the slashes before it skipped, up to the next slash, without a user name or port, unescaped,
/// lowercase. Chromium reads `about:<rest>` as
/// `chrome:<rest>` (its URL fixup), so `about://kill` and `about:/quit` are `chrome://kill` and `chrome://quit`.
static inline NSString* DewBlockedPageHostAfterColon(NSString* rest) {
  static NSCharacterSet* slashes;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    slashes = [NSCharacterSet characterSetWithCharactersInString:@"/\\"];
  });
  NSUInteger start = 0;
  while (start < rest.length && [slashes characterIsMember:[rest characterAtIndex:start]]) {
    start++;
  }
  NSString* host = [rest substringFromIndex:start];
  NSRange end = [host rangeOfCharacterFromSet:slashes];
  if (end.location != NSNotFound) {
    host = [host substringToIndex:end.location];
  }
  NSRange user = [host rangeOfString:@"@" options:NSBackwardsSearch];
  if (user.location != NSNotFound) {
    host = [host substringFromIndex:NSMaxRange(user)];
  }
  NSRange port = [host rangeOfString:@":"];
  if (port.location != NSNotFound) {
    host = [host substringToIndex:port.location];
  }
  return (host.stringByRemovingPercentEncoding ?: host).lowercaseString;
}

/// Whether an address read as `scheme://host/path` (canonical: lowercase scheme and host, as Chromium reads it) opens
/// the stand-in rather than itself. `about:<command>` is Chromium's `chrome://<command>`, slashes or not (an about:
/// address has no host of its own: what follows its colon is its path).
static inline BOOL DewBlockedPageNeedsStandIn(NSString* scheme, NSString* host, NSString* path) {
  if ([scheme isEqualToString:@"chrome-untrusted"] || [scheme isEqualToString:@"devtools"]) {
    return YES;
  }
  if ([scheme isEqualToString:@"chrome"]) {
    return [host isEqualToString:@"print"] || [DewEngineCommandHosts() containsObject:host];
  }
  if ([scheme isEqualToString:@"about"]) {
    NSString* rest = host.length ? [NSString stringWithFormat:@"//%@%@", host, path] : path;
    return [DewEngineCommandHosts() containsObject:DewBlockedPageHostAfterColon(rest)];
  }
  return NO;
}

/// `DewBlockedPageNeedsStandIn` for an address as text, without CEF: view-source: off, the scheme before the first
/// colon, the host after it as Chromium reads a standard address (its query and fragment off). The engine decides with
/// Chromium's own parse (`dew::BlockedPageStandIn`); this one decides which stand-ins report their address back.
static inline BOOL DewBlockedAddressNeedsStandIn(NSString* address) {
  NSString* a = [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  while ([a.lowercaseString hasPrefix:@"view-source:"]) {
    a = [a substringFromIndex:12];
  }
  NSRange colon = [a rangeOfString:@":"];
  if (colon.location == NSNotFound || colon.location == 0) {
    return NO;
  }
  NSString* scheme = [a substringToIndex:colon.location].lowercaseString;
  NSString* rest = [a substringFromIndex:NSMaxRange(colon)];
  NSRange end = [rest rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]];
  if (end.location != NSNotFound) {
    rest = [rest substringToIndex:end.location];
  }
  if ([scheme isEqualToString:@"about"]) {
    return DewBlockedPageNeedsStandIn(scheme, @"", rest);
  }
  return DewBlockedPageNeedsStandIn(scheme, DewBlockedPageHostAfterColon(rest), @"/");
}

/// A New Tab page (Chrome's blank tab): a tab Chrome makes on one (an extension's `tabs.create({})`) opens about:blank.
static inline BOOL DewIsEngineNewTabPage(NSString* scheme, NSString* host) {
  return [scheme isEqualToString:@"chrome"] &&
         ([host isEqualToString:@"newtab"] || [host isEqualToString:@"new-tab-page"] ||
          [host isEqualToString:@"new-tab-page-third-party"]);
}

/// The stand-in for `address` (as given, view-source: and all): `chrome://dew-blocked/?<address, percent-encoded>`.
static inline NSString* DewBlockedPageStandInAddress(NSString* address) {
  static NSCharacterSet* kept;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    kept = [NSCharacterSet
        characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
  });
  NSString* encoded = [address stringByAddingPercentEncodingWithAllowedCharacters:kept] ?: @"";
  return [NSString stringWithFormat:@"chrome://%@/?%@", DewBlockedPageStandInHost, encoded];
}

/// What a browser reports for `url`: the address a stand-in stands in for, or `url` as it is. Only an address that
/// opens the stand-in itself: anyone can type or open `chrome://dew-blocked/?https%3A%2F%2F…`, and that stays what it
/// is rather than a website the page never loaded (which a restore, sync or Dew's navigation policy would act on).
static inline NSURL* _Nullable DewBlockedPageShownURL(NSURL* _Nullable url) {
  if (!url || ![url.scheme.lowercaseString isEqualToString:@"chrome"] ||
      ![url.host.lowercaseString isEqualToString:DewBlockedPageStandInHost]) {
    return url;
  }
  NSURLComponents* parts = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
  NSString* address = parts.percentEncodedQuery.stringByRemovingPercentEncoding;
  NSURL* shown = address.length && DewBlockedAddressNeedsStandIn(address) ? [NSURL URLWithString:address] : nil;
  return shown ?: url;
}

/// What a browser reports for a page's `title`: a stand-in's error page is titled with its own address, so that's the
/// address it stands in for; any other title as it is.
static inline NSString* _Nullable DewBlockedPageShownTitle(NSString* _Nullable title) {
  NSString* prefix = [NSString stringWithFormat:@"chrome://%@/", DewBlockedPageStandInHost];
  if (![title.lowercaseString hasPrefix:prefix]) {
    return title;
  }
  NSURL* url = [NSURL URLWithString:title];
  NSURL* shown = DewBlockedPageShownURL(url);
  return shown && shown != url ? shown.absoluteString : title;
}

NS_ASSUME_NONNULL_END
