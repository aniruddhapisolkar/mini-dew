// Confirmations Chrome makes for an extension: installs, re-enables with new permissions, an
// extension's own `chrome.permissions.request` and removals.
//
// With Chromium patch 0032 Chrome makes none of these dialogs and asks Dew instead ("Chromium asks Dew" below). An
// engine without the patch (marker `dew_extension_prompts_v1` missing) gets no handler: Chrome's own dialogs show
// and the person answers them there, as in Chrome. Dew never claims, hides or presses Chrome's dialog windows. With the
// patch's version 2 (`dew_extension_prompts_v2`) Chrome also makes no window for an install: none for the prompt of a
// store download whose page went, and no window, New Tab page or "added" bubble after the install.
#import "DewInternal.h"

#import <objc/runtime.h>

#include <dlfcn.h>

#include "DewExtensionPromptMatch.h"

using namespace dew;

@interface DewExtensionPrompt ()
/// Asked by Chromium itself (patch 0032): the answer goes straight to Chrome.
- (instancetype)initWithKind:(DewExtensionPromptKind)kind
                        name:(NSString*)name
                 extensionID:(NSString* _Nullable)extensionID
                       lines:(NSArray<NSString*>*)lines
                chromePrompt:(DewChromeExtensionPrompt*)chromePrompt;
@end

@implementation DewExtensionPrompt {
  DewChromeExtensionPrompt* _chromePrompt;
  BOOL _ended;
}

- (instancetype)initWithKind:(DewExtensionPromptKind)kind
                        name:(NSString*)name
                 extensionID:(NSString*)extensionID
                       lines:(NSArray<NSString*>*)lines
                chromePrompt:(DewChromeExtensionPrompt*)chromePrompt {
  if ((self = [super init])) {
    _kind = kind;
    _extensionName = [name copy];
    _extensionID = [extensionID copy];
    _lines = [lines copy];
    _chromePrompt = chromePrompt;
    __weak DewExtensionPrompt* weakSelf = self;
    chromePrompt.withdrawnHandler = ^{
      DewExtensionPrompt* s = weakSelf;
      if (!s || s->_hasResponded || s->_ended) {
        return;
      }
      s->_ended = YES;
      if (s.endedHandler) {
        s.endedHandler();
      }
    };
  }
  return self;
}

- (void)respondAllow:(BOOL)allow {
  if (_hasResponded || _ended) {
    return;
  }
  _hasResponded = YES;
  [_chromePrompt answer:allow];
}

- (void)dealloc {
  // The app dropped it unanswered: the extension hears "no", as when its user cancels.
  if (!_hasResponded && !_ended) {
    [_chromePrompt answer:NO];
  }
}
@end

/// A window showing a page (Document Picture-in-Picture, a Chrome browser window): not one of Chrome's dialogs.
static BOOL HostsWebContents(NSView* view, int depth = 0) {
  if (!view || depth > 12) {
    return NO;
  }
  NSString* name = NSStringFromClass(view.class);
  if ([name containsString:@"WebContentsView"] || [name containsString:@"RenderWidgetHostView"]) {
    return YES;
  }
  for (NSView* sub in view.subviews) {
    if (HostsWebContents(sub, depth + 1)) {
      return YES;
    }
  }
  return NO;
}

static __weak DewEngineCore* g_promptEngine;

// Chrome Views windows made that could be a dialog (exactly Chrome's class, no ghost, no page in it), counted 50 ms
// after each is made: with patch 0032 an extension install, re-enable or removal makes none (self-tests).
static NSInteger g_viewsDialogWindowsMade = 0;
static BOOL g_viewsDialogWatcherInstalled = NO;

NSInteger DewViewsDialogWindowsMade(void) {
  return g_viewsDialogWindowsMade;
}

BOOL DewViewsDialogWatcherInstalled(void) {
  return g_viewsDialogWatcherInstalled;
}

/// A window Chrome's own confirmations can be: exactly Chrome's Views dialog class, no ghost, no page in it.
static BOOL MayBeDialog(NSWindow* w) {
  return w && [NSStringFromClass(w.class) isEqualToString:@"NativeWidgetMacNSWindow"] && ![DewEngineCore isGhostWindow:w] &&
         !HostsWebContents(w.contentView);
}

static void DewInstallChromePromptHandler(void);

void DewInstallExtensionPromptHandler(DewEngineCore* engine) {
  g_promptEngine = engine;
  DewInstallChromePromptHandler();
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class cls = NSClassFromString(@"NativeWidgetMacNSWindow");
    SEL sel = @selector(initWithContentRect:styleMask:backing:defer:);
    Method m = cls ? class_getInstanceMethod(cls, sel) : nullptr;
    if (!m) {
      Log("extension prompts: NativeWidgetMacNSWindow not found; Chrome's dialog windows aren't counted");
      return;
    }
    IMP original = method_getImplementation(m);
    IMP replacement = imp_implementationWithBlock(^id(NSWindow* self, NSRect rect, NSWindowStyleMask style, NSBackingStoreType backing, BOOL defer) {
      NSWindow* w = ((id(*)(id, SEL, NSRect, NSWindowStyleMask, NSBackingStoreType, BOOL))original)(self, sel, rect, style, backing, defer);
      if (w) {
        __weak NSWindow* weak = w;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
          if (MayBeDialog(weak)) {
            g_viewsDialogWindowsMade++;
          }
        });
      }
      return w;
    });
    // Inherited from NSWindow: added to the Views class only.
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
      method_setImplementation(m, replacement);
    }
    g_viewsDialogWatcherInstalled = YES;
  });
}

// MARK: - Chromium asks Dew (patch 0032)
//
// With patch 0032 Chromium makes none of its extension confirmation dialogs (install, re-enable with new permissions,
// an extension's permissions.request, removal): it hands each prompt here, with what its dialog would have said, and
// Dew's answer is Chrome's. Nothing is held, found or pressed. Dew's own internal pages get a yes at once, and only for
// the prompt Dew expected (DewExpectChromeExtensionPrompt); every other prompt goes to the person. Without the patch
// nothing is registered and Chrome's own dialogs ask.

namespace {

struct ChromePromptExports {
  void (*setHandler)(bool (*ask)(int, int, const char*), void (*withdrawn)(int)) = nullptr;
  bool (*answer)(int promptID, int answer) = nullptr;
  // Version 2: Chrome makes no window for an install while the handler is registered.
  bool nothingAfterInstalls = false;
};

const ChromePromptExports& ChromeExports() {
  static const ChromePromptExports exports = [] {
    ChromePromptExports e;
    void* handle = FrameworkImage();
    if (!handle || !dew::EngineExport(handle, "extension_prompts_v1")) {
      return e;
    }
    e.setHandler = (void (*)(bool (*)(int, int, const char*), void (*)(int)))
        dew::EngineExport(handle, "extension_prompts_set_handler");
    e.answer = (bool (*)(int, int))dew::EngineExport(handle, "extension_prompts_answer");
    if (!e.setHandler || !e.answer) {
      e = ChromePromptExports();
      return e;
    }
    e.nothingAfterInstalls = dew::EngineExport(handle, "extension_prompts_v2") != nullptr;
    return e;
  }();
  return exports;
}

BOOL g_chromeAsks = NO;

// Asked and not answered or withdrawn yet, by id.
NSMutableDictionary<NSNumber*, DewChromeExtensionPrompt*>* LiveChromePrompts() {
  static NSMutableDictionary* prompts = [NSMutableDictionary dictionary];
  return prompts;
}

NSString* StandardPath(NSString* path) {
  return path.length ? path.stringByResolvingSymlinksInPath.stringByStandardizingPath : nil;
}

}  // namespace

@interface DewChromeExtensionPrompt ()
- (instancetype)initWithID:(int)promptID browserID:(int)browserID info:(NSDictionary*)info;
- (void)chromeWithdrew;
@end

@implementation DewChromeExtensionPrompt

- (instancetype)initWithID:(int)promptID browserID:(int)browserID info:(NSDictionary*)info {
  if ((self = [super init])) {
    NSString* (^text)(NSString*) = ^NSString*(NSString* key) {
      return [info[key] isKindOfClass:NSString.class] ? info[key] : nil;
    };
    _promptID = promptID;
    _browserID = browserID;
    _kind = text(@"kind") ?: @"other";
    _extensionID = text(@"extensionId") ?: @"";
    _name = text(@"name").length ? text(@"name") : (_extensionID.length ? _extensionID : @"An extension");
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    for (id line in [info[@"permissions"] isKindOfClass:NSArray.class] ? info[@"permissions"] : @[]) {
      if ([line isKindOfClass:NSString.class] && [line length]) {
        [lines addObject:line];
      }
    }
    _lines = [lines copy];
    _triggeringExtensionID = text(@"triggeringExtensionId");
    _triggeringExtensionName = text(@"triggeringExtensionName");
    _profilePath = text(@"profilePath");
  }
  return self;
}

- (void)finishWith:(int)value {
  if (_done) {
    return;
  }
  _done = YES;
  [LiveChromePrompts() removeObjectForKey:@(_promptID)];
  _withdrawnHandler = nil;
  const ChromePromptExports& e = ChromeExports();
  const bool sent = e.answer && e.answer(_promptID, value);
  Log("extension prompt %d (%s, %s): answered %d%s", _promptID, _kind.UTF8String, _extensionID.UTF8String, value,
      sent ? "" : " (Chrome no longer waiting)");
}

- (void)answer:(BOOL)yes {
  [self finishWith:yes ? 1 : 0];
}

- (void)abort {
  [self finishWith:-1];
}

- (void)chromeWithdrew {
  if (_done) {
    return;
  }
  _done = YES;
  [LiveChromePrompts() removeObjectForKey:@(_promptID)];
  Log("extension prompt %d (%s, %s): withdrawn by Chrome", _promptID, _kind.UTF8String, _extensionID.UTF8String);
  void (^handler)(void) = _withdrawnHandler;
  _withdrawnHandler = nil;
  if (handler) {
    // Chrome withdraws from inside its dialog's Close() or destructor: Dew's prompt goes (and the next queued one
    // shows) on a later turn, out of Chrome's call.
    dispatch_async(dispatch_get_main_queue(), handler);
  }
}

@end

// Dew's own decisions, waiting for Chrome's prompt.
@interface DewExpectedChromePrompt : NSObject
@property(nonatomic, weak) DewBrowser* page;
@property(nonatomic, copy) NSString* kind;
@property(nonatomic, copy) NSString* extensionID;
@property(nonatomic, copy) NSString* profilePath;
@property(nonatomic) NSTimeInterval until;
@end

@implementation DewExpectedChromePrompt
@end

static NSMutableArray<DewExpectedChromePrompt*>* ExpectedChromePrompts() {
  static NSMutableArray* expected = [NSMutableArray array];
  return expected;
}

BOOL DewEngineAsksExtensionPrompts(void) {
  return g_chromeAsks;
}

BOOL DewEngineShowsNothingAfterInstalls(void) {
  return g_chromeAsks && ChromeExports().nothingAfterInstalls;
}

void DewExpectChromeExtensionPrompt(DewBrowser* page, NSString* kind, NSString* extensionID, NSTimeInterval seconds) {
  if (!g_chromeAsks || !page || !kind.length || (extensionID && extensionID.length != 32)) {
    return;
  }
  DewExpectedChromePrompt* e = [DewExpectedChromePrompt new];
  e.page = page;
  e.kind = kind;
  e.extensionID = extensionID;
  e.profilePath = StandardPath(page.requestContextPath);
  e.until = NSProcessInfo.processInfo.systemUptime + seconds;
  [ExpectedChromePrompts() addObject:e];
}

static std::string StdString(NSString* s) {
  return s.length ? std::string(s.UTF8String) : std::string();
}

/// The expectation `prompt` fulfills (taken out), if any (dew::extprompts::FitOf); expired ones go.
static DewExpectedChromePrompt* TakeExpectation(DewChromeExtensionPrompt* prompt) {
  NSMutableArray<DewExpectedChromePrompt*>* expected = ExpectedChromePrompts();
  const double now = NSProcessInfo.processInfo.systemUptime;
  dew::extprompts::Prompt asked;
  asked.kind = StdString(prompt.kind);
  asked.extension_id = StdString(prompt.extensionID);
  asked.browser_id = prompt.browserID;
  asked.profile_path = StdString(StandardPath(prompt.profilePath));
  asked.triggering_extension_id = StdString(prompt.triggeringExtensionID);
  for (DewExpectedChromePrompt* e in [expected copy]) {
    DewBrowser* page = e.page;
    dew::extprompts::Expectation waiting;
    waiting.kind = StdString(e.kind);
    waiting.extension_id = StdString(e.extensionID);
    waiting.page_browser_id = page ? (int)page.cefIdentifier : 0;
    waiting.page_live = page && !page.isClosed;
    waiting.page_internal = page.isInternal;
    waiting.profile_path = StdString(e.profilePath);
    waiting.until = e.until;
    switch (dew::extprompts::FitOf(waiting, asked, now)) {
      case dew::extprompts::Fit::kDrop:
        [expected removeObject:e];
        break;
      case dew::extprompts::Fit::kSkip:
        break;
      case dew::extprompts::Fit::kMatch:
        [expected removeObject:e];
        return e;
    }
  }
  return nil;
}

/// Who answers `prompt`: the page's store install flow, or the person in Dew's prompts.
static void RouteChromePrompt(DewChromeExtensionPrompt* prompt) {
  DewEngineCore* engine = g_promptEngine;
  if (prompt.done) {
    return;
  }
  DewBrowser* page = engine && prompt.browserID ? [engine browserForCefIdentifier:prompt.browserID] : nil;
  const dew::extprompts::Route route = dew::extprompts::RouteOf(StdString(prompt.kind), page && !page.isClosed,
                                                              page.isInternal,
                                                              !engine || engine.isQuitting || engine.isShutDown);
  if (route == dew::extprompts::Route::kAbort) {
    [prompt abort];
    return;
  }
  if (route == dew::extprompts::Route::kDecline) {
    // Dew's own hidden page asked for something Dew didn't expect: nobody may say yes for it.
    Log("extension prompt %d (%s, %s): from an internal page, not expected: no", prompt.promptID, prompt.kind.UTF8String,
        prompt.extensionID.UTF8String);
    [prompt answer:NO];
    return;
  }
  if (route == dew::extprompts::Route::kPermissionPrompt || route == dew::extprompts::Route::kRemovalPrompt) {
    const BOOL removal = route == dew::extprompts::Route::kRemovalPrompt;
    NSArray<NSString*>* lines = prompt.lines;
    if (removal && prompt.triggeringExtensionName.length) {
      lines = @[ [NSString stringWithFormat:@"Asked by %@", prompt.triggeringExtensionName] ];
    }
    DewExtensionPrompt* p = [[DewExtensionPrompt alloc] initWithKind:removal ? DewExtensionPromptKindRemoval : DewExtensionPromptKindPermissions
                                                              name:prompt.name
                                                       extensionID:prompt.extensionID.length ? prompt.extensionID : nil
                                                             lines:lines
                                                      chromePrompt:prompt];
    if ([engine.delegate respondsToSelector:@selector(engine:extensionPrompt:)]) {
      [engine.delegate engine:engine extensionPrompt:p];
    } else {
      [p respondAllow:NO];
    }
    return;
  }
  // An install ("install", or "external", "repair", "other").
  if (route == dew::extprompts::Route::kPageInstall) {
    [page chromeAsksInstall:prompt];
    return;
  }
  __weak DewEngineCore* weakEngine = engine;
  DewExtensionInstallRequest* request = [[DewExtensionInstallRequest alloc] initWithID:prompt.extensionID
                                                                                name:prompt.name
                                                                                icon:nil
                                                                         permissions:prompt.lines
                                                                             handler:^(BOOL install) {
                                                                               [prompt answer:install];
                                                                               if (install) {
                                                                                 [weakEngine ensureExtensionsManagementObserver];
                                                                               }
                                                                             }];
  request.finalConfirmation = YES;
  [engine.delegate engine:engine extensionInstallRequest:request];
}

static bool AskChromePrompt(int promptID, int browserID, const char* json) {
  DewEngineCore* engine = g_promptEngine;
  if (!engine || engine.isQuitting || engine.isShutDown || !json) {
    return false;
  }
  NSData* data = [NSData dataWithBytes:json length:strlen(json)];
  id info = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  DewChromeExtensionPrompt* prompt = [[DewChromeExtensionPrompt alloc] initWithID:promptID
                                                                      browserID:browserID
                                                                           info:[info isKindOfClass:NSDictionary.class] ? info : @{}];
  LiveChromePrompts()[@(promptID)] = prompt;
  Log("extension prompt %d (%s) for %s from Chrome (browser %d, %lu line(s)); no Chrome dialog", promptID,
      prompt.kind.UTF8String, prompt.extensionID.UTF8String, browserID, (unsigned long)prompt.lines.count);
  if (TakeExpectation(prompt)) {
    Log("extension prompt %d: Dew's own decision (internal page)", promptID);
    [prompt answer:YES];  // Chrome posts the answer: safe inside its call
    return true;
  }
  // Out of Chrome's call.
  dispatch_async(dispatch_get_main_queue(), ^{
    RouteChromePrompt(prompt);
  });
  return true;
}

static void ChromeWithdrewPrompt(int promptID) {
  [LiveChromePrompts()[@(promptID)] chromeWithdrew];
}

void DewEndChromeExtensionPromptsOfBrowser(NSInteger cefIdentifier) {
  if (!cefIdentifier) {
    return;
  }
  for (DewChromeExtensionPrompt* prompt in LiveChromePrompts().allValues) {
    if (prompt.browserID == cefIdentifier) {
      void (^handler)(void) = prompt.withdrawnHandler;
      prompt.withdrawnHandler = nil;
      [prompt abort];
      if (handler) {
        handler();
      }
    }
  }
}

void DewEndAllChromeExtensionPrompts(void) {
  NSArray<DewChromeExtensionPrompt*>* live = LiveChromePrompts().allValues;
  if (live.count) {
    Log("extension prompts: quitting; %lu asked by Chrome aborted", (unsigned long)live.count);
  }
  for (DewChromeExtensionPrompt* prompt in live) {
    void (^handler)(void) = prompt.withdrawnHandler;
    prompt.withdrawnHandler = nil;
    [prompt abort];
    if (handler) {
      handler();
    }
  }
}

static void DewInstallChromePromptHandler(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const ChromePromptExports& e = ChromeExports();
    if (!e.setHandler) {
      Log("extension prompts: engine without patch 0032; Chrome's own dialogs ask");
      return;
    }
    e.setHandler(&AskChromePrompt, &ChromeWithdrewPrompt);
    g_chromeAsks = YES;
    Log("extension prompts: Chrome asks Dew (patch 0032%s); none of its extension dialogs is made%s",
        e.nothingAfterInstalls ? " v2" : "", e.nothingAfterInstalls ? ", nor anything after an install" : "");
  });
}
