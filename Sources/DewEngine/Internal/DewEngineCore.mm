// DewEngineCore: Chromium lifecycle, command line, profiles (request contexts), downloads, shutdown.
#import "DewInternal.h"
#import "DewClient.h"
#import "DewEngineInfo.h"
#import "DewPumpActivity.h"
#include "DewQuitMarks.h"
#include "DewFeatureSwitches.h"
#include "DewQuietInstallOwner.h"
#include "DewOrphanedDownloads.h"

#import <objc/runtime.h>
#import <UserNotifications/UserNotifications.h>
#include <dlfcn.h>
#include <CommonCrypto/CommonDigest.h>
#include <atomic>
#include <algorithm>
#include <mutex>
#include <string>
#include <vector>
#include <fcntl.h>
#include <libproc.h>
#include <os/lock.h>
#include <sys/proc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <unistd.h>

#include "include/cef_parser.h"
#include "include/cef_task.h"
#include "include/cef_version.h"
#include "include/cef_version_info.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"

namespace dew {

// Download cancellation is queued on Chromium's UI runner. Keep browser tabs alive until it has run: a Web Store
// download completing with no remaining tab can crash Chromium while creating its extension install prompt.
class DownloadCancelBarrier final : public CefTask {
 public:
  explicit DownloadCancelBarrier(void (^done)(void)) : done_([done copy]) {}
  void Execute() override { done_(); }
 private:
  void (^done_)(void);
  IMPLEMENT_REFCOUNTING(DownloadCancelBarrier);
};

// Quit: runs a block on the thread it is posted to.
class QuitBarrierTask final : public CefTask {
 public:
  explicit QuitBarrierTask(void (^run)(void)) : run_([run copy]) {}
  void Execute() override { run_(); }
 private:
  void (^run_)(void);
  IMPLEMENT_REFCOUNTING(QuitBarrierTask);
};

// Quit: |done| runs on the UI thread once a task posted now has gone to the IO thread and back, so after every IO-thread
// task posted before it and every UI-thread task posted before its return (each thread runs its default queue in order).
static void PostIORoundTrip(void (^done)(void)) {
  void (^back)(void) = [done copy];
  CefPostTask(TID_IO, new QuitBarrierTask(^{
    CefPostTask(TID_UI, new QuitBarrierTask(back));
  }));
}

// DEW_QUIT_FIXED_WAITS=1: the quit's two waits are fixed times again (250 ms once every browser and window is gone,
// 50 ms before CefShutdown), exactly as before they waited for Chromium to be done. Read once.
static bool QuitFixedWaits() {
  static const bool fixed = [] {
    const char* v = getenv("DEW_QUIT_FIXED_WAITS");
    return v && strcmp(v, "1") == 0;
  }();
  return fixed;
}

// The quit's settle wait: once every browser and window is gone, at most this long.
constexpr double kQuitSettleMs = 250;
// Round trips through the IO thread the settle wait needs: the first runs what was posted before the last browser and
// window went (the Browser deletions), the second what those posted in turn.
constexpr int kQuitSettleRoundTrips = 2;
// The drain before CefShutdown: at most this long (its fixed time).
constexpr double kQuitDrainSeconds = 0.05;

static bool g_verbose = getenv("DEW_ENGINE_VERBOSE") != nullptr;

// dew-engine.log: past this size it becomes dew-engine.previous.log (replacing the one before) and a new one starts,
// so it never takes more than about twice this. Each line is written before Log returns (one write(2), about 2 µs): the
// lines right before a crash are on disk even when the process dies.
static off_t g_logLimit = 10 << 20;
static os_unfair_lock g_logLock = OS_UNFAIR_LOCK_INIT;
static FILE* g_logFile = nullptr;
static off_t g_logSize = 0;
static std::string g_logPath;

static void OpenLog() {
  struct stat st;
  if (stat(g_logPath.c_str(), &st) == 0 && st.st_size >= g_logLimit) {
    rename(g_logPath.c_str(), (g_logPath.substr(0, g_logPath.size() - 4) + ".previous.log").c_str());
  }
  g_logFile = fopen(g_logPath.c_str(), "a");
  g_logSize = g_logFile && fstat(fileno(g_logFile), &st) == 0 ? st.st_size : 0;
}

// With g_logLock held.
static void WriteLogLine(double t, const char* buf) {
  if (!g_logFile && g_logPath.empty()) {
    if (DewEngineCore* engine = [DewEngineCore current]) {
      g_logPath = ToStd([engine.userDataDirectory.path stringByAppendingPathComponent:@"dew-engine.log"]);
    }
  }
  if (!g_logFile && !g_logPath.empty()) {
    OpenLog();
  }
  if (g_logFile) {
    int n = fprintf(g_logFile, "[%.3f] %s\n", t, buf);
    fflush(g_logFile);
    g_logSize += n > 0 ? n : 0;
    if (g_logSize >= g_logLimit) {
      fclose(g_logFile);
      g_logFile = nullptr;
      OpenLog();
    }
  }
}

void Log(const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  char buf[4096];
  vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  double t = CFAbsoluteTimeGetCurrent();
  os_unfair_lock_lock(&g_logLock);
  WriteLogLine(t, buf);
  os_unfair_lock_unlock(&g_logLock);
  if (g_verbose) {
    fprintf(stderr, "[dew-engine %.3f] %s\n", t, buf);
  }
}

void LogLinesBounded(const std::vector<std::string>& lines, const std::string& path) {
  const double t = CFAbsoluteTimeGetCurrent();
  bool locked = false;
  for (int attempt = 0; attempt < 100 && !(locked = os_unfair_lock_trylock(&g_logLock)); ++attempt) {
    usleep(10000);
  }
  if (locked) {
    for (const std::string& line : lines) {
      WriteLogLine(t, line.c_str());
    }
    os_unfair_lock_unlock(&g_logLock);
    return;
  }
  // The lock's holder is stuck (maybe the very thread being reported): append to the file directly instead.
  const int fd = path.empty() ? -1 : open(path.c_str(), O_WRONLY | O_APPEND | O_CLOEXEC);
  if (fd < 0) {
    return;
  }
  for (const std::string& line : lines) {
    char buf[4200];
    const int n = snprintf(buf, sizeof(buf), "[%.3f] %s\n", t, line.c_str());
    if (n > 0 && write(fd, buf, std::min((size_t)n, sizeof(buf) - 1)) < 0) {
      break;
    }
  }
  close(fd);
}

std::string LogPath() {
  os_unfair_lock_lock(&g_logLock);
  std::string path = g_logPath;
  os_unfair_lock_unlock(&g_logLock);
  return path;
}

void SetLogLimitForTesting(off_t bytes) {
  os_unfair_lock_lock(&g_logLock);
  g_logLimit = bytes > 0 ? bytes : (10 << 20);
  os_unfair_lock_unlock(&g_logLock);
}

std::string ToStd(NSString* s) {
  return s ? std::string(s.UTF8String ?: "") : std::string();
}

NSString* ToNS(const CefString& s) {
  std::string u = s.ToString();
  return [[NSString alloc] initWithBytes:u.data() length:u.size() encoding:NSUTF8StringEncoding] ?: @"";
}

NSURL* ToURL(const CefString& s) {
  if (s.empty()) {
    return nil;
  }
  return [NSURL URLWithString:ToNS(s)];
}

double NowMs() {
  return CFAbsoluteTimeGetCurrent() * 1000.0;
}

bool LaunchMarksOn() {
  static const bool on = [] {
    const char* v = getenv("DEW_LAUNCH_MARKS");
    return v && strcmp(v, "1") == 0;
  }();
  return on;
}

namespace {
// The process's start (the kernel's), in the wall clock: the app's LaunchMarks counts from the same point.
double ProcessStartMs() {
  static const double start = [] {
    struct kinfo_proc info = {};
    size_t size = sizeof(info);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &size, nullptr, 0) != 0) {
      return NSDate.date.timeIntervalSince1970 * 1000.0;
    }
    return info.kp_proc.p_un.__p_starttime.tv_sec * 1000.0 + info.kp_proc.p_un.__p_starttime.tv_usec / 1000.0;
  }();
  return start;
}
std::mutex g_launch_lock;
std::vector<std::string> g_launch_taken;
double g_contexts_ms = 0;
uint64_t g_contexts_n = 0;
}  // namespace

void LaunchMark(const char* name) {
  if (!LaunchMarksOn()) {
    return;
  }
  const double ms = NSDate.date.timeIntervalSince1970 * 1000.0 - ProcessStartMs();
  {
    std::lock_guard<std::mutex> hold(g_launch_lock);
    if (std::find(g_launch_taken.begin(), g_launch_taken.end(), name) != g_launch_taken.end()) {
      return;
    }
    g_launch_taken.emplace_back(name);
  }
  fprintf(stderr, "dew launch: %s %.1f ms\n", name, ms);
}

void LaunchNoteContextMade(double ms) {
  std::lock_guard<std::mutex> hold(g_launch_lock);
  g_contexts_ms += ms;
  g_contexts_n += 1;
}

NSDictionary* LaunchEngineStats() {
  double pump_ms = 0, pump_max = 0;
  uint64_t pump_n = 0;
  PumpLaunchTotals(&pump_ms, &pump_n, &pump_max);
  std::lock_guard<std::mutex> hold(g_launch_lock);
  return @{@"pumpMs" : @(pump_ms), @"pumpTurns" : @(pump_n), @"pumpMaxMs" : @(pump_max),
           @"contextsMs" : @(g_contexts_ms), @"contexts" : @(g_contexts_n)};
}

namespace {
// CEF's own --disable-features as it was before Dew merged its list in (OnBeforeCommandLineProcessing); the
// self-test `cef-disabled-features-kept` checks that each of its entries is still on the final list.
std::string g_cef_own_disabled_features;

// Safe Browsing stays on only in a run that names its own flagged downloads (`--safebrowsing-manual-download-blacklist`,
// the `prompts` self-test's; a Release build never passes it on): set in OnBeforeCommandLineProcessing, read by
// ApplyChromiumUIOff.
bool g_keepSafeBrowsing = false;

CefScopedLibraryLoader* g_library_loader = nullptr;
bool g_library_loaded = false;

// Loads the CEF framework once (main thread): before the engine starts when its version is asked first
// (`chromiumMajorVersion`), otherwise in `startWithSettings:`. Loading isn't starting: no Chromium code runs.
bool LoadLibraryOnce() {
  if (!g_library_loader) {
    g_library_loader = new CefScopedLibraryLoader();
    g_library_loaded = g_library_loader->LoadInMain();
  }
  return g_library_loaded;
}

// Uninstalling any extension makes Chromium's AppShortcutManager delete the extension's (nonexistent)
// app shims, which creates ~/Applications/Chromium Apps.localized and sets its folder icon through IconServices (a
// simulated-fault report per uninstall). There is no switch for it; at least never let Chromium set that icon.
void InstallAppsFolderIconGuard() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    SEL sel = @selector(setIcon:forFile:options:);
    Method m = class_getInstanceMethod(NSWorkspace.class, sel);
    if (!m) {
      return;
    }
    IMP original = method_getImplementation(m);
    IMP replacement = imp_implementationWithBlock(^BOOL(NSWorkspace* ws, NSImage* image, NSString* path,
                                                        NSWorkspaceIconCreationOptions options) {
      if ([path.lastPathComponent hasSuffix:@"Apps.localized"]) {
        dew::Log("not setting Chromium's apps-folder icon on %s", path.UTF8String);
        return NO;
      }
      return ((BOOL(*)(id, SEL, NSImage*, NSString*, NSWorkspaceIconCreationOptions))original)(ws, sel, image, path,
                                                                                              options);
    });
    method_setImplementation(m, replacement);
  });
}

// Chrome's video Picture-in-Picture window (VideoOverlayWindowViews) is a frameless floating widget that relies on
// AppKit's window frame for its corner radius, which leaves it square here (2026-09-29). It gets the app's page
// radius (`setPictureInPictureCornerRadius:`) the way NativeWidgetNSWindowBridge::CreateContentView rounds widgets that
// ask for rounded corners: a clipping layer on the content view. The window is translucent, so Chromium re-derives its
// shadow from the rounded shape when it shows. Its frame is a titled one with a zero-height titlebar, which still drew
// a 1 pt line along the top edge, past the rounded corners: a transparent titlebar draws nothing.
// NativeWidgetMac::InitNativeWidget sets the level and Spaces behavior before the content view.
CGFloat g_pipCornerRadius = 10;
BOOL g_pipCornersContinuous = YES;

// The floating video on another app's full-screen Space too, as the system's own Picture in Picture is. Joining all
// Spaces and being a full-screen auxiliary isn't enough there: the window server shows a window of an app that isn't in
// front on another app's full-screen Space only with a window tag AppKit gives non-activating panels (and every window
// of an app without a Dock icon). Measured on macOS 26 and 27: Chromium's floating video and a floating all-Spaces
// window of Dew's were off screen there, a non-activating panel on screen; with that one tag (0x200000000000, read from
// the panel) the window showed there too, even one first shown while that Space was in front. AppKit decides it once,
// when the window server's window is made (-_allowedInOtherAppsFullScreenSpaceWithCollectionBehavior:, asked from
// -_commonAwake), and Chromium makes the float's at init, before anything says it's the float; asking again later
// changes nothing. So the tag is set here, on the floating video alone (floating, joining all Spaces, a full-screen
// auxiliary), as it's ordered in, once per window-server window. Only that: no "prevents activation", the panel's
// other tag, so a click on it still activates Dew as before.
constexpr uint64_t kAllowedInOtherAppsFullScreenTag = 0x200000000000ULL;

void AllowInOtherAppsFullScreenSpaces(NSWindow* window) {
  using MainConnection = int (*)();
  using SetTags = int (*)(int, uint32_t, const uint64_t*, int);
  static MainConnection connection = nullptr;
  static SetTags setTags = nullptr;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    void* sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    connection = sky ? (MainConnection)dlsym(sky, "SLSMainConnectionID") : nullptr;
    setTags = sky ? (SetTags)dlsym(sky, "SLSSetWindowTags") : nullptr;
    if (!connection || !setTags) {
      dew::Log("SkyLight's window tags missing: the floating video stays off other apps' full-screen Spaces");
    }
  });
  if (!connection || !setTags) {
    return;
  }
  const uint64_t tags = kAllowedInOtherAppsFullScreenTag;
  if (const int error = setTags(connection(), (uint32_t)window.windowNumber, &tags, 64)) {
    dew::Log("floating video: SLSSetWindowTags failed (%d)", error);
  }
}

void InstallPictureInPictureOverOtherAppsFullScreen(Class cls) {
  static const void* kTaggedWindowNumber = &kTaggedWindowNumber;
  SEL order = @selector(orderWindow:relativeTo:);
  Method orderMethod = class_getInstanceMethod(cls, order);
  if (!orderMethod) {
    return;
  }
  // The class's own, or (inherited) the superclass's as it is at each call: Dew's ghost-window hooks go on Chromium's
  // base window class later, and a frameless window must still reach them.
  const BOOL ownsOrder =
      method_getImplementation(orderMethod) != class_getMethodImplementation(class_getSuperclass(cls), order);
  IMP ownOrder = ownsOrder ? method_getImplementation(orderMethod) : nullptr;
  IMP orderReplacement = imp_implementationWithBlock(^(NSWindow* window, NSWindowOrderingMode place, NSInteger other) {
    const NSWindowCollectionBehavior both =
        NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    const BOOL isFloat = place != NSWindowOut && window.level == NSFloatingWindowLevel &&
                         (window.collectionBehavior & both) == both;
    // Before it's ordered in when the window server's window is there already (Chromium's are made at init), so it
    // shows at once on the Space in front; else as soon as there is one.
    auto tagOnce = ^{
      if (window.windowNumber > 0 &&
          [objc_getAssociatedObject(window, kTaggedWindowNumber) integerValue] != window.windowNumber) {
        objc_setAssociatedObject(window, kTaggedWindowNumber, @(window.windowNumber), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AllowInOtherAppsFullScreenSpaces(window);
      }
    };
    if (isFloat) {
      tagOnce();
    }
    IMP next = ownOrder ?: class_getMethodImplementation(class_getSuperclass(cls), order);
    ((void (*)(id, SEL, NSWindowOrderingMode, NSInteger))next)(window, order, place, other);
    if (isFloat) {
      tagOnce();
    }
  });
  if (!class_addMethod(cls, order, orderReplacement, method_getTypeEncoding(orderMethod))) {
    method_setImplementation(orderMethod, orderReplacement);
  }
}

void InstallPictureInPictureCorners() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class cls = NSClassFromString(@"NativeWidgetMacFramelessNSWindow");
    SEL sel = @selector(setContentView:);
    Method m = cls ? class_getInstanceMethod(cls, sel) : nullptr;
    if (!m) {
      dew::Log("NativeWidgetMacFramelessNSWindow missing: Picture-in-Picture windows keep square corners");
      return;
    }
    IMP original = method_getImplementation(m);
    IMP replacement = imp_implementationWithBlock(^(NSWindow* window, NSView* view) {
      ((void (*)(id, SEL, NSView*))original)(window, sel, view);
      if (view && window.level == NSFloatingWindowLevel &&
          (window.collectionBehavior & NSWindowCollectionBehaviorCanJoinAllSpaces)) {
        // Over a window in macOS full screen too (the browser window's green button, a page's full-screen video
        // window, a mini-window's): a window that joins all Spaces still stays out of full-screen ones unless it's an
        // auxiliary of them, so Picture in Picture asked there came up on the desktop you'd left.
        window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenAuxiliary;
        // It stays on screen when Dew is hidden (⌘H), as the system's own Picture in Picture does (WebKit pages'):
        // a video floats while you're in another app. Quit puts this back before its own hide
        // (`AppDelegate.leaveScreenForQuit`), so there it goes with Dew as before.
        window.canHide = NO;
        window.titlebarAppearsTransparent = YES;
        view.wantsLayer = YES;
        view.layer.cornerRadius = g_pipCornerRadius;
        view.layer.cornerCurve = g_pipCornersContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
        view.layer.masksToBounds = YES;
      }
    });
    // Inherited from NSWindow: add it to the Chromium class only, so no other window is affected.
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
      method_setImplementation(m, replacement);
    }
    InstallPictureInPictureOverOtherAppsFullScreen(cls);
  });
}

// Chromium patch 0094: the floating video window's own minimize and close ask the app first
// (`setPictureInPictureCloseHandler:`). The handler takes the close or leaves it to Chromium; one that takes it closes
// the window later through the patch's proceed, once (a second call does nothing).
BOOL (^g_pipCloseHandler)(BOOL, dispatch_block_t) = nil;

bool PictureInPictureCloseAsked(bool pause) {
  BOOL (^handler)(BOOL, dispatch_block_t) = g_pipCloseHandler;
  if (!handler) {
    return false;
  }
  static auto proceed = (bool (*)(bool))EngineExport("pip_window_ui_exit_proceed_v1");
  __block bool done = false;
  dispatch_block_t close = ^{
    if (done || !proceed) {
      return;
    }
    done = true;
    proceed(pause);
  };
  return handler(pause, close);
}

// macOS's "Fill code … From Messages" bubble sat a sidebar's width left of the code field, and ~9 pt off with the
// sidebar closed (2026-10-15). AppKit's -[NSAutoFillHeuristicController
// _showOneTimeCodeAutoFillIfNecessaryForTextInputContext:view:selectedTextRect:] turns the caret's screen rect into one
// relative to [view.window convertRectToScreen:view.frame], which is the view's place on screen only when its superview
// sits at the window's origin, and SafariPlatformSupport places the bubble taking that rect as window coordinates (its
// password list converts from the view; the code bubble doesn't). A page view sits inside its page card, so the bubble
// lands off by the card's offset in the window. Chromium's own geometry is not involved. AppKit gets the window's root
// view instead: at the window's origin, unflipped and, like the page view, not a text field (the only other things
// SafariPlatformSupport reads from it), so the same math yields the caret's window coordinates.
void InstallOneTimeCodeAnchorFix() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class cls = NSClassFromString(@"NSAutoFillHeuristicController");
    SEL sel = NSSelectorFromString(@"_showOneTimeCodeAutoFillIfNecessaryForTextInputContext:view:selectedTextRect:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : nullptr;
    NSMethodSignature* sig = m ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(m)] : nil;
    if (!sig || sig.numberOfArguments != 5 || sig.methodReturnType[0] != 'v' ||
        strcmp([sig getArgumentTypeAtIndex:2], "@") != 0 || strcmp([sig getArgumentTypeAtIndex:3], "@") != 0 ||
        strncmp([sig getArgumentTypeAtIndex:4], "{CGRect=", 8) != 0) {
      dew::Log("one-time code AutoFill: AppKit's placement method %s; its bubble keeps AppKit's position",
              m ? "has another signature" : "is missing");
      return;
    }
    IMP original = method_getImplementation(m);
    IMP replacement = imp_implementationWithBlock(^(id controller, id context, NSView* view, NSRect selectedTextRect) {
      // Dew's command bar field (Lazy Search, ⌘T): no code is ever typed there, and the check built a window inside ⌘T's
      // first frame (4 ms).
      NSView* field = view;
      if ([view isKindOfClass:NSTextView.class] && [((NSTextView*)view).delegate isKindOfClass:NSView.class]) {
        field = (NSView*)((NSTextView*)view).delegate;
      }
      if ([NSStringFromClass(field.class) hasSuffix:@"NavigableNSTextField"]) {
        return;
      }
      NSView* anchor = view;
      if ([view isKindOfClass:NSView.class] && [NSStringFromClass(view.class) isEqualToString:@"RenderWidgetHostViewCocoa"]) {
        NSView* root = view.window.contentView.superview ?: view.window.contentView;
        if (root && !root.isFlipped && NSEqualPoints(root.frame.origin, NSZeroPoint)) {
          anchor = root;
        }
      }
      ((void (*)(id, SEL, id, NSView*, NSRect))original)(controller, sel, context, anchor, selectedTextRect);
    });
    method_setImplementation(m, replacement);
  });
}

// Dew owns tab persistence, but Chrome keeps its own session (<profile>/Sessions) and CEF sets "continue where you
// left off" (session.restore_on_startup = LAST) whenever persist_session_cookies is on — which Dew needs so that
// session cookies survive restarts (Chrome restores them only with that pref or after a crash). After an unclean exit
// (crash, force quit, SIGTERM/SIGKILL) the last session still had open windows, and Chrome's SessionService restored
// them as soon as the first browser opened on the next launch: Chrome-created duplicates of Dew's pages, plus the
// engine's internal chrome://extensions page. Without Chrome's session files there is nothing to restore; the session
// cookies are unaffected (they live in the cookie store).
// `account`: only that account's profiles (an account switch: other accounts' may still be loaded); nil: every profile.
void DropChromiumSessions(NSString* root, NSString* account) {
  NSFileManager* fm = NSFileManager.defaultManager;
  NSArray* legacy = @[ @"Current Session", @"Last Session", @"Current Tabs", @"Last Tabs" ];
  for (NSString* entry in [fm contentsOfDirectoryAtPath:root error:nil]) {
    if (account && ![entry isEqualToString:account] && ![entry hasPrefix:[account stringByAppendingString:@"."]]) {
      continue;
    }
    NSString* profile = [root stringByAppendingPathComponent:entry];
    if (![fm fileExistsAtPath:[profile stringByAppendingPathComponent:@"Preferences"]]) {
      continue;  // not a profile directory
    }
    NSMutableArray* removed = [NSMutableArray array];
    for (NSString* name in [@[ @"Sessions" ] arrayByAddingObjectsFromArray:legacy]) {
      NSString* path = [profile stringByAppendingPathComponent:name];
      if ([fm fileExistsAtPath:path] && [fm removeItemAtPath:path error:nil]) {
        [removed addObject:name];
      }
    }
    if (removed.count) {
      dew::Log("dropped Chromium's own session data in %s: %s", entry.UTF8String,
              [removed componentsJoinedByString:@", "].UTF8String);
    }
  }
}

// The folders of isolated profiles deleted while the app ran (`-setProfileFolder:deleted:`), removed at the next launch
// before Chromium opens any: it keeps a loaded profile's files open until it quits, so only its cookies and cache could
// go at once, not its site storage (localStorage, IndexedDB, service workers).
NSString* const kDeletedProfileFolders = @"Deleted Profiles.plist";

// `listDirectory`: where the list is (the account's shared profile with account data); `account`: the account whose
// isolated profiles they are (their folders are `<account>.Isolated-…` in `root`).
void RemoveDeletedProfileFolders(NSString* listDirectory, NSString* root, NSString* account) {
  NSString* list = [listDirectory stringByAppendingPathComponent:kDeletedProfileFolders];
  NSFileManager* fm = NSFileManager.defaultManager;
  for (id name in [NSArray arrayWithContentsOfFile:list] ?: @[]) {
    if (![name isKindOfClass:NSString.class] || ![name hasPrefix:@"Isolated-"] || [name containsString:@"/"]) {
      continue;
    }
    NSString* folder = account ? [NSString stringWithFormat:@"%@.%@", account, name] : name;
    if ([fm removeItemAtPath:[root stringByAppendingPathComponent:folder] error:nil]) {
      dew::Log("removed the folder of a deleted profile: %s", [name UTF8String]);
    }
  }
  [fm removeItemAtPath:list error:nil];
}

// Cached Info.plist dictionary for the bundled CEF framework (avoid repeated XML plist parsing on launch).
static NSDictionary* CEFInfoDictionary() {
  static NSDictionary* cached = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
    if (frameworks.length > 0) {
      NSString* plistPath =
          [frameworks stringByAppendingPathComponent:@"Chromium Embedded Framework.framework/Resources/Info.plist"];
      cached = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    }
  });
  return cached;
}

// A Dew patch's switch: dew-NAME.
static std::string PatchSwitch(const char* name) {
  return std::string("dew-") + name;
}

// Chromium patches in the CEF framework (scripts/build-codec-cef.sh lists them in its Info.plist: DewChromiumPatches;
// DewEngineInfo.h).
NSArray<NSString*>* ChromiumPatches() {
  return EngineInfoPatches(CEFInfoDictionary());
}

// "High refresh rate", live (Chromium patch 0027, `DewEngineSettings.liveMainFrameRate`): every renderer starts with
// ThrottleMainFrameTo60Hz, and the renderer-side app lifts it while `g_mainFrameFullRate` (dew_main_frame_full_rate_v1).
// A renderer learns the rate from its command line when it starts (kMainFrameFullRateSwitch), and from
// DEW_MSG_MAIN_FRAME_RATE at each frame attach (a spare renderer started before a change, a cross-site navigation's new
// renderer; never from extra_info, which CEF hands every renderer of a page as it was at the page's creation) and on
// each change. Set on the UI (main) thread; read there, the atomics only so a stray read elsewhere is defined.
// A PDF renderer always runs at full rate, decided in the renderer helper (DewMainFrameRate.h): the launch hook below
// can't tell one apart (Chromium adds --pdf-renderer after CEF's OnBeforeChildProcessLaunch), and CEF gives Dew no
// frame of it, so the changes never reach it.
std::atomic<bool> g_mainFrameRateLive{false};
std::atomic<bool> g_mainFrameFullRate{false};
std::atomic<bool> g_mainFrameRateEverChanged{false};
std::atomic<bool> g_blockHiddenAutoplay{false};
std::atomic<bool> g_engineShuttingDown{false};
constexpr char kMainFrameFullRateSwitch[] = "dew-main-frame-full-rate";

// Patch 0038 is in this engine and the app's notification center delegate was installed for it (set before
// CefInitialize, read on the main thread).
bool g_siteNotificationsUseUN = false;

// Browser-process CefApp.
class App : public CefApp, public CefBrowserProcessHandler {
 public:
  explicit App(DewEngineSettings* settings) : settings_(settings) {}

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

  // Launch marks (DEW_LAUNCH_MARKS=1): when Chromium first launches each kind of child process (the default does nothing).
  // Also "High refresh rate" (patch 0027): each renderer's rate at its start, while the switch is live
  // (g_mainFrameRateLive), "1" or "0". CEF calls this on the UI thread for each child process.
  void OnBeforeChildProcessLaunch(CefRefPtr<CefCommandLine> command_line) override {
    const std::string type = command_line->GetSwitchValue("type").ToString();
    if (type == "renderer") {
      if (g_mainFrameRateLive.load(std::memory_order_relaxed)) {
        command_line->AppendSwitchWithValue(kMainFrameFullRateSwitch,
                                            g_mainFrameFullRate.load(std::memory_order_relaxed) ? "1" : "0");
      }
      if (g_blockHiddenAutoplay.load(std::memory_order_relaxed)) {
        static const std::string blockSwitch = PatchSwitch("block-hidden-autoplay");
        command_line->AppendSwitch(blockSwitch);
      }
      // Developer mode's pages without Dew: known to a new renderer before any of its documents.
      const std::string noDew = dew::NoDewSitesSwitchValue();
      if (!noDew.empty()) {
        command_line->AppendSwitchWithValue(dew::kNoDewSitesSwitch, noDew);
      }
    }
    if (!LaunchMarksOn()) {
      return;
    }
    if (type == "renderer") {
      LaunchMark("engine.firstRendererLaunch");
    } else if (type == "gpu-process") {
      LaunchMark("engine.firstGpuLaunch");
    } else if (type == "utility") {
      LaunchMark("engine.firstUtilityLaunch");
    }
  }

  void OnBeforeCommandLineProcessing(const CefString& process_type,
                                     CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) {
      return;
    }
    if (settings_.useMockKeychain) {
      command_line->AppendSwitch("use-mock-keychain");
    }
    if (settings_.inProcessGPU) {
      command_line->AppendSwitch("in-process-gpu");
    }
    // Dew decides about popups itself (OnBeforePopup -> BrowserHandleDelegate.willOpen); Chrome's
    // blocker would block async OAuth window.open() calls.
    command_line->AppendSwitch("disable-popup-blocking");
    // Autoplay allowed by default (page preference default "Allow").
    command_line->AppendSwitchWithValue("autoplay-policy", "no-user-gesture-required");
    // Cast/DIAL discovery triggers the macOS local-network TCC prompt and is not used.
    // GlicActorUi (default-on in 154 and 156) null-derefs in ActorUiContentsContainerController::OnWebContentsAttached
    // for Chrome-style BrowserViews in frameless CefWindows (browser-process SIGSEGV at creation). Glic is
    // Google-only UI we never host.
    // FedCM, the one exception to showing none of Chromium's own UI besides print preview: on with Chromium patch 0055
    // only, and then only its core prompts (Chromium's bubble, its IdP pop-up as a Dew pop-up card); every other FedCM
    // feature is named off (dew::FedCmDisabledFeatures). An engine without 0055 keeps FedCm off: its button-mode dialog
    // crashed the browser in Dew's windows.
    // Google-only calls with a feature switch. AimEnabled: AI Mode's kill switch; with it on, Chromium asks
    // www.google.com/async/folae whether AI Mode is available, at startup and when the Google cookies or the network
    // change, with the profile's Google cookies. Dew never shows the omnibox or new tab page AI Mode lives in.
    // PreconnectToSearch: Chromium keeps a connection open to its own default search engine, which Dew never sets, so
    // always www.google.com (a connection only, no request or cookies); with Google as Dew's search engine, the first
    // search after a while sets up its own connection again.
    // FileChooserMinWindowSize (158, crbug.com/479258455): Chromium refuses <input type=file> and
    // showDirectoryPicker() when the page's top-level window is under 400x300, so a dialog can't hide under a tiny
    // site-opened window. Each Dew page is its own child window sized to the page, so Chromium measured the page: a
    // narrow side page or a small mini-window got no file chooser. Nothing in Dew can hide the dialog that way: Dew's
    // file panel floats free of the page's window (not a sheet on it), site pop-ups become cards inside Dew's windows,
    // and Chromium's picture-in-picture rules for choosers stay on. The one feature covers both checks
    // (file_select_helper.cc and file_system_chooser.cc), and the cancel when a window shrinks under that size while
    // the chooser is open.
    // NetworkTimeServiceQuerying: Chromium's clock check, which asks http://clients2.google.com/time/1/current at every
    // launch and then at random. Dew's certificate card has its own clock check, against Dew's server
    // (`ServerClock`).
    // AutofillAiWalletPrivatePasses: skips Chromium's synchronous LocalAuthentication XPC check on every new tab
    // (Dew manages autofill and passwords itself). OptimizationHints, OptimizationGuideModelDownloading,
    // SegmentationPlatform, AutofillServerCommunication: unused Google ML/autofill services Dew never hosts.
    // PdfSaveToDrive: the PDF viewer's Save to Drive button. Its flow needs a Google account signed in to Chromium
    // itself, which a Dew profile never has, so Chromium opens its add-account pop-up through the page's
    // OpenURLFromTab; Dew opens that address as its own page (Client::OnOpenURLFromTab), Chromium gets no pop-up back,
    // and its account chooser's CHECK(add_account_popup_) crashed the app. Off, the viewer shows no such button.
    const bool fedcmInEmbedder = dew::FedCmEnabled();
    Log("engine: FedCM %s", fedcmInEmbedder ? "on (patch 0055)" : "off (no patch 0055 in this framework, or DEW_ENGINE_NO_FEDCM)");
    std::string disabled = "MediaRouter,DialMediaRouteProvider,GlobalMediaControls,GlicActorUi,Glic," +
                           dew::FedCmDisabledFeatures(fedcmInEmbedder) + ","
                           "AimEnabled,PreconnectToSearch,FileChooserMinWindowSize,AutofillAiWalletPrivatePasses,"
                           "OptimizationHints,OptimizationGuideModelDownloading,SegmentationPlatform,"
                           "AutofillServerCommunication,LensOverlay,LensStandalone,ShoppingList,PriceInsights,"
                           "ProductSpecifications,DiscountAutofill,HistoryEmbeddings,HistoryClusters,ReadAnything,"
                           "ReadAnythingReadAloud,Compose,TabOrganization,TabGroupsSaveV2,"
                           "TabGroupSyncServiceDesktopMigration,PlusAddressesEnabled,"
                           "AutofillPredictionImprovements,SegmentationPlatformUkmEngine,"
                           "OptimizationGuideOnDeviceModel,PdfSaveToDrive,NetworkTimeServiceQuerying";
    // Non-official Chromium builds (e.g. the proprietary-codec CEF build) apply the field-trial testing
    // config by default, which breaks helper launches (GPU process error 1003). Harmless on stock CEF.
    command_line->AppendSwitch("disable-field-trial-config");
    // HTTP auth goes to CefRequestHandler::GetAuthCredentials (→ app prompt) instead of Chrome's login dialog.
    command_line->AppendSwitch("disable-chrome-login-prompt");
    command_line->AppendSwitch("no-first-run");
    // Dew hosts its own sync, default-browser UX, and app shell: skip Chromium's unused Google Sync,
    // domain reliability, default-app preinstalls, and client-side phishing ML services at startup.
    command_line->AppendSwitch("disable-sync");
    command_line->AppendSwitch("disable-domain-reliability");
    command_line->AppendSwitch("disable-default-apps");
    command_line->AppendSwitch("disable-client-side-phishing-detection");
    // Dew registers zero CefResourceRequestHandler / CefSchemeHandlerFactory hooks: bypass CEF's ProxyURLLoaderFactory
    // (patch 0046) so every HTTP(S) subresource flows directly Renderer <-> NetworkService like Chrome 158 (ignored by
    // frameworks without 0046; DEW_NO_DIRECT_LOADER=1 disables).
    if (!getenv("DEW_NO_DIRECT_LOADER")) {
      command_line->AppendSwitch("dew-direct-url-loader-factory");
    }
    // Needs the Chromium patch docs/engine-cef-patches/0001-single-tab-browser-windows.patch (ignored by a stock
    // framework): every tab Chrome creates itself gets its own Browser, never a second tab in an existing one.
    command_line->AppendSwitch("single-tab-browser-windows");
    // The windows Chrome makes itself (extension tabs.create / windows.create, the Web Store's post-install tab,
    // popups of those) get no tab strip, toolbar, location bar, bookmark bar or infobars, so the adopted page fills its
    // window and Chrome shows no toolbar bubbles for it (needs the Chromium patch
    // docs/engine-cef-patches/0019-chrome-windows-without-top-ui.patch; ignored by a framework without it,
    // where the measured insets of Chrome's UI keep it out of the page instead).
    command_line->AppendSwitch("chrome-windows-without-top-ui");
    // Extensions are told Dew's pages (CEF's Views-hosted TYPE_POPUP browsers) are normal windows: chrome.windows types
    // and windowTypes filters, tabs.query's windowType, window event filters. Hosted extension popups and side panels, and
    // a site's pop-up window (window.open with a window's features), stay popups (extra info dew_window_type). Needs the Chromium patch
    // docs/engine-cef-patches/0064-dew-pages-are-normal-windows.patch; ignored by a framework without it, where
    // the popup shim in the helper (kPopupShim) still stands a page's window in for a normal one in hosted popups.
    command_line->AppendSwitch("dew-pages-are-normal-windows");
    // Dew owns tab persistence: Chrome must never record or restore a session of its own (needs the Chromium patch
    // docs/engine-cef-patches/0002-no-session-restore.patch; ignored by a framework without it — the session files are
    // then removed before CefInitialize instead, see DropChromiumSessions).
    command_line->AppendSwitch("no-session-restore");
    // Chromium never asks accounts.google.com/ListAccounts which Google accounts the cookie jar holds. Otherwise it
    // asks at every launch (the sync session metrics recorder and the account investigator read the list, for every
    // profile) and again whenever Google's sign-in cookie changes, sending the person's Google cookies; Chrome sign-in
    // is off, so nothing uses the answer. No feature or pref stops it (needs the Chromium patch
    // docs/engine-cef-patches/0020-no-gaia-list-accounts.patch; ignored by a framework without it).
    command_line->AppendSwitch("no-gaia-list-accounts");
    // Extension update checks (Web Store extensions, to update.googleapis.com) carry only what the server needs to
    // answer them: no roll-call or active-day pings, install dates, install location, hardware details or exact macOS
    // version, and no install, update or uninstall event pings. Component updates are left as they are (needs the
    // Chromium patch docs/engine-cef-patches/0079-extension-update-checks-without-usage-data.patch; ignored by
    // a framework without it).
    command_line->AppendSwitch("dew-strip-extension-update-data");
    if (getenv("DEW_ENGINE_MEDIA_LOG")) {
      // Diagnostics for media capture failures (getUserMedia AbortError): every MediaStreamRequestResult and device
      // start/stop in chromium.log.
      command_line->AppendSwitchWithValue(
          "vmodule", "media_stream_manager=2,media_stream_dispatcher_host=1,user_media_processor=1,video_capture_manager=1,"
                     "audio_input_device_manager=1,media_stream_ui_proxy=1,media_access_query=1");
    }
    command_line->AppendSwitch("no-default-browser-check");
    // An extension using chrome.debugger (the Claude extension) adds no "started debugging this browser" infobar to
    // the page. (Chrome's print preview stays on purpose, tab-modal over the page that prints.)
    command_line->AppendSwitch("silent-debugger-extension-api");
    if (settings_.accountProfile) {
      // With patch 0048 (`dew_release_global_request_context_v1`), boot Chromium's initial profile directly into the
      // active account's directory so we never initialize an unused Default profile (saving ~20-35 MB RAM and ~25-45 ms
      // cold launch). On account switch, `letGoOfAccountProfile` releases the global request context so Chromium unloads
      // the initial account's profile cleanly. Without patch 0048 (or with DEW_NO_SINGLE_PROFILE_BOOT=1), keep Chromium
      // on `Default` and load the account's profile as a separate context.
      if (dew::ReleaseGlobalRequestContextSupported() && dew::OffTheRecordOfProfileSupported() &&
          !getenv("DEW_NO_SINGLE_PROFILE_BOOT")) {
        command_line->AppendSwitchWithValue("profile-directory", ToStd(settings_.accountProfile));
      } else {
        command_line->AppendSwitchWithValue("profile-directory", "Default");
      }
    } else if (!command_line->HasSwitch("profile-directory")) {
      // Pin non-account launches to `Default` so `Local State` `profile.last_used` never loads an account profile.
      command_line->AppendSwitchWithValue("profile-directory", "Default");
    }
    if (settings_.unpackedExtensions.count) {
      NSMutableArray* paths = [NSMutableArray array];
      for (NSURL* u in settings_.unpackedExtensions) {
        [paths addObject:u.path];
      }
      command_line->AppendSwitchWithValue("load-extension", ToStd([paths componentsJoinedByString:@","]));
      // Chromium 137+ ignores --load-extension unless this feature is disabled.
      disabled += ",DisableLoadExtensionCommandLineSwitch";
    }
    if (settings_.browserPipe && BrowserPipe::Get()->IsReady()) {
      command_line->AppendSwitch("remote-debugging-pipe");
    }
    // Chrome's page buttons that ask for a permission (<usermedia>, <camera>, <microphone>, <geolocation>; on by
    // default in 154 and 156, Google Meet uses <usermedia>) need Chrome's own prompt: an Allow through the CEF prompt aborts
    // the browser process. Without them pages ask the usual way (getUserMedia → the Dew media prompt).
    // FedCM's page side follows the same rule (dew::FedCmDisabledBlinkFeatures): without patch 0055 there's no
    // IdentityCredential or navigator.credentials.get({identity}), so sites see no FedCM.
    // Speech recognition (`webkitSpeechRecognition`, `SpeechRecognition`) isn't in pages: Chromium sends what the
    // microphone hears to Google's speech service. Speech synthesis (`speechSynthesis`, the Mac's voices) stays.
    std::string blinkDisabled = "UserMediaElement,CameraAndMicrophoneElements,GeolocationElement," +
                                dew::FedCmDisabledBlinkFeatures(fedcmInEmbedder) +
                                ",ScriptedSpeechRecognition,UnprefixedSpeechRecognition";
    std::string blinkEnabled;  // none of Dew's own; tests may add some (extraSwitches)
    // An extension's process runs at user-blocking priority while any of its workers runs (Chromium's
    // ExtensionServiceWorkerVoter, off by default in 154 and 156). Without it Chromium's process priority policy leaves an
    // extension's process at the lowest (background) priority while none of its pages shows,
    // --disable-renderer-backgrounding or not: on a busy Mac a password manager's worker then answered a focused login
    // field 10–25 s late, and its inline menu never opened. The cost: every extension's process competes with the shown
    // page for as long as its worker runs, and password managers often keep theirs running (Chrome turned the voter off
    // after it regressed performance metrics, crbug.com/493556675). Chrome's narrower
    // ExtensionServiceWorkerPriorityVoter (on by default) boosts only workers holding webRequestBlocking, which MV3
    // grants only to policy-installed extensions, so it never covers a password manager.
    // With Chromium patch 0016 a lease replaces it: an extension's worker runs at user-blocking priority for 10 s after
    // someone uses the extension (its content script in a shown page asking it with the person's activation or first
    // in a document, an action / command / menu click, an editable field focused or typed in: `leaseExtensionsTyping:`),
    // and while that request is open (up to 30 s); at background priority otherwise, so an idle password manager no
    // longer competes with the page. DEW_ENGINE_EXTENSION_BROAD_VOTER=1 keeps the voter (a fallback);
    // DEW_ENGINE_EXTENSION_LEASE_SECONDS sets the lease (1–60; test arms 3, 10, 30).
    // Measurement switches: each leaves one piece of Dew's own work on pages out, for speed and
    // power arms. None is set in normal use; each is logged.
    // DEW_ENGINE_CHROMIUM_PASSKEYS (tests' positive control) lets WebAuthn flows through to Chromium's own UI.
    for (const char* arm : {"DEW_ENGINE_NO_PAGE_SCRIPTS", "DEW_ENGINE_NO_COLOR_OBSERVER", "DEW_ENGINE_NO_EDIT_OBSERVER",
                            "DEW_ENGINE_NO_MEDIA_OBSERVER", "DEW_ENGINE_NO_FOCUS_REPORTS", "DEW_ENGINE_SKIP_SCRIPTS",
                            "DEW_ENGINE_NO_TOP_SAMPLE", "DEW_ENGINE_NO_PAGE_PICTURE", "DEW_ENGINE_NO_EXTENSION_SW_VOTER",
                            "DEW_ENGINE_KEY_SEARCH_ON_HIDE", "DEW_ENGINE_NO_157_DEFAULTS", "DEW_ENGINE_NO_157_V8",
                            "DEW_ENGINE_NO_157_FEATURES", "DEW_ENGINE_NO_NATIVE_FORM_SIGNAL",
                            "DEW_ENGINE_CHROMIUM_PASSKEYS", "DEW_ENGINE_NO_GPU_EVICT", "DEW_ENGINE_GPU_EVICT_ARGS",
                            "DEW_ENGINE_NO_NATIVE_TOP_COPY", "DEW_ENGINE_NO_IDLE_THROTTLE",
                            "DEW_ENGINE_NO_158_PERF", "DEW_ENGINE_PARK_COMPOSITOR",
                            "DEW_ENGINE_NO_PARK_COMPOSITOR", "DEW_ENGINE_PARK_COMPOSITOR_ARGS",
                            "DEW_ENGINE_NO_BLOCK_HIDDEN_AUTOPLAY", "DEW_NO_SINGLE_PROFILE_BOOT",
                            "DEW_PASSKEY_JS_GATE"}) {
      if (const char* v = getenv(arm)) {
        Log("engine: measurement switch %s=%s", arm, v);
      }
    }
    // DEW_FIELDS_CLICK (FieldsClick.swift) & DEW_FIELDS_INJECT (helper_app.mm): always logged.
    {
      const char* v = getenv("DEW_FIELDS_CLICK");
      const std::string value = v ? v : "";
      const bool known = value == "always" || value == "flag" || value == "gated" || value == "absent" || value == "narrow";
      Log("engine: measurement switch DEW_FIELDS_CLICK=%s%s", known ? value.c_str() : "narrow",
          known ? "" : (value.empty() ? " (default)" : " (unknown value, default)"));
    }
    {
      const char* v = getenv("DEW_FIELDS_INJECT");
      const std::string value = v ? v : "";
      const bool start = value == "start";
      Log("engine: measurement switch DEW_FIELDS_INJECT=%s%s", start ? "start" : "late",
          (start || value == "late") ? "" : (value.empty() ? " (default)" : " (unknown value, default)"));
    }
    // 0026 v2 / 0040 v3 / 0051 v4: which filter the renderers are asked for (the helper switches v2/v3/v4 on by name).
    if (dew::NativeFormSignalV2Exported() || dew::NativeFormSignalV3Exported() || dew::NativeFormSignalV4Exported() ||
        getenv("DEW_ENGINE_FORM_SIGNAL")) {
      const char* v = getenv("DEW_ENGINE_FORM_SIGNAL");
      Log("engine: form signal %s (DEW_ENGINE_FORM_SIGNAL=%s; engine v2=%d v3=%d v4=%d)",
          dew::NativeFormSignalFilter(), v ? v : "unset",
          dew::NativeFormSignalV2Exported() ? 1 : 0, dew::NativeFormSignalV3Exported() ? 1 : 0,
          dew::NativeFormSignalV4Exported() ? 1 : 0);
    }
    std::string enabled = "ExtensionServiceWorkerVoter";
    // Patch 0016's feature.
    const std::string leaseFeature = "DewExtensionLease";
    // Whether the engine has the patches' exports (patch 0009's marker, in every release engine).
    Log("engine: patch exports %s", dew::EngineExport("page_discard_supported") ? "dew_" : "none");
    NSDictionary<NSString*, NSString*>* env = NSProcessInfo.processInfo.environment;
    if (ExtensionLease().lease && ![env[@"DEW_ENGINE_EXTENSION_BROAD_VOTER"] isEqualToString:@"1"]) {
      enabled = leaseFeature;
      const NSInteger seconds = env[@"DEW_ENGINE_EXTENSION_LEASE_SECONDS"].integerValue;
      if (seconds >= 1 && seconds <= 60) {
        enabled += ":seconds/" + std::to_string(seconds);
      }
    }
    // DEW_ENGINE_NO_EXTENSION_SW_VOTER=1 (measurement only): neither the voter nor the lease.
    if (getenv("DEW_ENGINE_NO_EXTENSION_SW_VOTER")) {
      enabled = "";
    }
    // V8 flags for every renderer: one --js-flags switch, its pieces joined with commas (gin splits on them). Chromium
    // copies the browser's --js-flags to each renderer it launches (RenderProcessHostImpl's kSwitchNames). An extra
    // switch's flags go after Dew's defaults: V8 applies them in order, so `--no-fast-api-indexof` there wins.
    std::vector<std::string> jsFlags, extraJSFlags;
    for (NSString* key in settings_.extraSwitches) {
      NSString* value = settings_.extraSwitches[key];
      if ([key isEqualToString:@"disable-features"]) {
        disabled += "," + ToStd(value);
        continue;
      }
      if ([key isEqualToString:@"disable-blink-features"]) {
        blinkDisabled += "," + ToStd(value);
        continue;
      }
      if ([key isEqualToString:@"enable-features"]) {
        enabled += (enabled.empty() ? "" : ",") + ToStd(value);
        continue;
      }
      if ([key isEqualToString:@"enable-blink-features"]) {
        blinkEnabled += (blinkEnabled.empty() ? "" : ",") + ToStd(value);
        continue;
      }
      if ([key isEqualToString:@"js-flags"]) {
        extraJSFlags.push_back(ToStd(value));
        continue;
      }
      if (value.length) {
        command_line->AppendSwitchWithValue(ToStd(key), ToStd(value));
      } else {
        command_line->AppendSwitch(ToStd(key));
      }
    }
    // Chromium patch 0009: a hidden page is freed in place, keeping its history and page state (content's
    // WebContentsDiscard, on by default only on Android). DEW_ENGINE_NO_PAGE_DISCARD=1 leaves it off: pages are then
    // freed by closing their browser, as on an engine without the patch. Either way only Dew discards a page:
    // Chrome's own discards (an extension's chrome.tabs.discard, urgent discarding) would free one it shows or reads.
    if (PageDiscard().discard) {
      command_line->AppendSwitch("embedder-page-discards");
      if (!getenv("DEW_ENGINE_NO_PAGE_DISCARD")) {
        enabled += std::string(enabled.empty() ? "" : ",") + "WebContentsDiscard";
      }
    }
    auto listed = [](const std::string& list, const std::string& name) {
      size_t start = 0;
      while (true) {
        const size_t comma = list.find(',', start);
        const size_t end = comma == std::string::npos ? list.size() : comma;
        if (dew::FeatureListEntryName(std::string_view(list).substr(start, end - start)) == name) {
          return true;
        }
        if (comma == std::string::npos) {
          return false;
        }
        start = comma + 1;
      }
    };
    const std::string cefDisabled = command_line->GetSwitchValue("disable-features").ToString();
    g_cef_own_disabled_features = cefDisabled;
    const std::string cefEnabled = command_line->GetSwitchValue("enable-features").ToString();
    auto listedDisabled = [](const std::string& list, const std::string& name) {
      return dew::DisabledFeatureListContains(list, name);
    };
    auto isDisabled = [&](const std::string& name) {
      return listedDisabled(disabled, name) ||
             (name != "KillOnInvalidNavigationHeaders" && listedDisabled(cefDisabled, name));
    };
    // Chrome 157's shipped defaults.
    // On Chromium 158+ these V8 flags and Blink/net features are already on by default; kept explicit here for
    // compatibility with Chromium 156 engines and the DEW_ENGINE_NO_157_* A/B switches. Two steps, measured apart:
    // DEW_ENGINE_NO_157_DEFAULTS=1 leaves both out, DEW_ENGINE_NO_157_V8=1 the V8 step, DEW_ENGINE_NO_157_FEATURES=1
    // the feature step. A name on Dew's `disabled` list (its own or an extra switch's) stays off and is logged.
    static const char* const k157V8Flags[] = {
        // V8 calls a DOM list's own indexOf through the fast API (156's Blink marks NodeList [V8EnableIndexOf]).
        "--fast-api-indexof",
        // V8 turns a DOM iterable such as a NodeList into an array through the fast API (spread, Array.from). 157 adds
        // a validity guard and changes prototype handling: the case to test is a page that patches
        // NodeList.prototype[Symbol.iterator] and then spreads one.
        "--fast-api-iterable-to-list",
    };
    static const char* const k157Features[] = {
        // Blink decodes a streamed script's text itself (script_streamer.cc is the same in 156 and 157).
        "DecodeScriptsInBlink",
        // base's UTF-8 / UTF-16 conversions take a fast path for all-ASCII text.
        "UtfConversionAsciiFastPath",
        // The HTTP disk cache reads and writes zstd-compressed entries. Always both: compression without
        // decompression writes entries the cache can't read back.
        "HttpCacheZstdDecompression",
        "HttpCacheZstdCompression",
        // QUIC keeps its cached server crypto configs under memory pressure, so 0-RTT resumption keeps working.
        "IgnoreQuicCryptoConfigMemoryPressure",
    };
    const bool no157 = getenv("DEW_ENGINE_NO_157_DEFAULTS") != nullptr;
    const int chromiumMajor = cef_version_info(4);
    const bool isChromium158OrNewer = chromiumMajor >= 158;
    // On Chromium 158+ let Chromium's own shipped V8 and Blink/HTTP-cache defaults govern rather than forcing
    // Chromium 156->157 workarounds (e.g. HttpCacheZstdCompression / DecodeScriptsInBlink), while still disabling
    // speculative viewport preloading that causes post-load idle renderer wakeups.
    if (!no157 && !isChromium158OrNewer && !getenv("DEW_ENGINE_NO_157_V8")) {
      for (const char* flag : k157V8Flags) {
        jsFlags.push_back(flag);
      }
    }
    jsFlags.insert(jsFlags.end(), extraJSFlags.begin(), extraJSFlags.end());
    // Disable speculative viewport preloading unless explicitly enabled via extra switches, preventing post-load
    // hidden preload work and idle renderer wakeups regardless of Chromium 157 default kill switches.
    for (const char* preload : {"PreloadingEagerViewportHeuristics", "PreloadingModerateViewportHeuristics"}) {
      if (!listed(enabled, preload) && !listed(cefEnabled, preload) && !listedDisabled(disabled, preload)) {
        disabled += std::string(disabled.empty() ? "" : ",") + preload;
      }
    }
    // The zstd pair goes on or off together on all Chromium versions: either one effectively disabled in the final
    // CEF-first disable list disables both, so the cache never writes zstd entries without matching decompression.
    disabled = dew::ApplyZstdDisablePairing(std::move(disabled), cefDisabled);
    if (!no157 && !isChromium158OrNewer && !getenv("DEW_ENGINE_NO_157_FEATURES")) {
      for (const char* feature : k157Features) {
        const std::string name = std::string(feature).substr(0, std::string(feature).find(':'));
        if (dew::ShouldSkip157CompatFeature(name, cefEnabled, enabled, cefDisabled, disabled,
                                            /*zstdDefaultOn=*/isChromium158OrNewer)) {
          Log("engine: Chrome 157 default %s kept off (on Dew's disabled list)", name.c_str());
          continue;
        }
        // Already on through an extra switch (maybe with its own parameters): listing it twice is a duplicate trial.
        if (listed(enabled, name) || listed(cefEnabled, name)) {
          continue;
        }
        enabled += std::string(enabled.empty() ? "" : ",") + feature;
      }
    }
    // Chromium patch 0027 ("High refresh rate", live): the throttle is always on, so its 60 Hz interval exists in every
    // renderer (Chromium works it out only when the display's rate changes), and each renderer lifts it while pages are at
    // full rate (g_mainFrameFullRate). Without the export, the app's launch-time choice stands (extraSwitches).
    if (settings_.liveMainFrameRate && MainFrameFullRateExported()) {
      g_mainFrameRateLive.store(true, std::memory_order_relaxed);
      g_mainFrameFullRate.store(settings_.mainFrameFullRate, std::memory_order_relaxed);
      if (!listed(enabled, "ThrottleMainFrameTo60Hz") && !listed(cefEnabled, "ThrottleMainFrameTo60Hz")) {
        enabled += std::string(enabled.empty() ? "" : ",") + "ThrottleMainFrameTo60Hz";
      }
      Log("engine: high refresh rate switches live (patch 0027): pages at %s from the start",
          settings_.mainFrameFullRate ? "the display's rate" : "60 Hz");
    } else if (settings_.liveMainFrameRate) {
      Log("engine: no dew_main_frame_full_rate_v1 (patch 0027): high refresh rate as chosen at launch");
    }
    // Chromium patch 0036: evict hidden single-tab ghost-window GPU tile surfaces (IOSurface) via one empty
    // root-compositor flush on eviction, keeping 2 hidden saved frames warm (so a 2-pane split screen or 3-tab
    // cycling stays instant on quick switches) and culling idle hidden frames to 0 after 10 s.
    // Gated on the engine export so older engines are untouched. Kill switch: DEW_ENGINE_NO_GPU_EVICT=1.
    if (dew::HiddenGpuEvictExported() && !getenv("DEW_ENGINE_NO_GPU_EVICT")) {
      const char* customArgs = getenv("DEW_ENGINE_GPU_EVICT_ARGS");
      const std::string evictArgs = (customArgs && *customArgs) ? std::string(customArgs) : std::string("2,10");
      const std::string evictSwitch = PatchSwitch("evict-hidden-gpu");
      if (!command_line->HasSwitch(evictSwitch)) {
        command_line->AppendSwitchWithValue(evictSwitch, evictArgs);
      }
      for (const char* feature : {"HideDelegatedFrameHostMac", "NotifyCompositorOfWindowVisibilityOnMacOs",
                                  "VizBufferQueueDiscardOnVisibilityChange"}) {
        if (!isDisabled(feature) && !listed(enabled, feature) && !listed(cefEnabled, feature)) {
          enabled += std::string(enabled.empty() ? "" : ",") + feature;
        }
      }
      const std::string effectiveArgs = command_line->GetSwitchValue(evictSwitch).ToString();
      Log("engine: hidden GPU frame eviction on (patch 0036, args=%s)", effectiveArgs.c_str());
    }
    // Upstream Chromium 158 idle throttling & background memory reclamation: shorten hidden-while-loading grace from
    // 300 s -> 5 s so background JS timers drop to 1/min promptly, and stagger background renderer memory purges across
    // 45-110 s (past the immediate post-load fresh-idle window and well before 2-min settled idle) to avoid a
    // simultaneous 19-renderer GC/purge spike right after multi-tab opens. AlignWakeUps and TimerSlackMac are
    // intentionally omitted: both are off by default in Chromium 158 and apply process-wide to foreground renderers/GPU,
    // adding 8 ms frame jitter at 120 Hz. Kill switch: DEW_ENGINE_NO_IDLE_THROTTLE=1.
    if (isChromium158OrNewer && !getenv("DEW_ENGINE_NO_IDLE_THROTTLE")) {
      static const char* const k158IdleFeatures[] = {
          "IntensiveWakeUpThrottling:grace_period_seconds/5",
          "MemoryPurgeInBackground:memory_purge_background_min_delay/45s/memory_purge_background_max_delay/110s",
          "ThrottleUnimportantFrameTimers",
      };
      for (const char* feature : k158IdleFeatures) {
        const std::string name = std::string(feature).substr(0, std::string(feature).find(':'));
        if (!isDisabled(name) && !listed(enabled, name) && !listed(cefEnabled, name)) {
          enabled += std::string(enabled.empty() ? "" : ",") + feature;
        }
      }
    }
    // Upstream Chromium 158 macOS performance features shipped in Chrome 158 Stable that CEF's
    // --disable-field-trial-config leaves off by default (V8 allocation-limit & code-cache tuning, Skia Graphite &
    // GPU init/cache/cmd-buffer, HTTP/zstd/network/image-decode/font/Blink/background memory-trim wins).
    // Experimental Canary V8/Oilpan trials (V8Flag_turbolev, V8Flag_homomorphic_ic, V8MaxValidPolymorphicMapCount,
    // V8SideStepTransitions, LazyParseInlineStyleSheets, UseIcu4xNormalizer, MemoryConsumerForNGShapeCache,
    // LRUCacheMemoryConsumer) and SkipPostTaskForCallbacks stay out. HeapVectorPromptlyFree keeps Blink's default:
    // the Speedometer run that disabled it also changed several V8 and Blink flags.
    // Kill switch: DEW_ENGINE_NO_158_PERF=1.
    const bool no158Perf = getenv("DEW_ENGINE_NO_158_PERF") != nullptr;
    if (isChromium158OrNewer && !no158Perf) {
      static const char* const k158PerfFeatures[] = {
          // V8 allocation limits & cache maintenance (Chrome 158 Stable defaults)
          "V8Flag_sqrt_allocation_limits:sqrt_allocation_limits_factor/80/sqrt_allocation_limits_slow_factor/80/sqrt_allocation_limits_minimal_factor/20/sqrt_allocation_limits_min_growing_factor/1.1/sqrt_allocation_limits_max_growing_factor/4",
          "V8Flag_code_cache_source_hash_sha256",
          "V8Flag_intl_date_time_pattern_generator_cache_eviction",
          // GPU, Skia Graphite, compositing & display
          // CADisplayLinkInGpu, SkipPostTaskForCallbacks, and SingleVideoFrameRateThrottling are intentionally
          // omitted: CADisplayLinkInGpu replaces CVDisplayLinkMac with undocumented SLSGetDisplayLink +
          // WindowServerEventPumpThread on NSRunLoop, and SkipPostTaskForCallbacks regressed Speedometer throughput
          // across DOM suites on M4 Pro.
          "SkiaGraphiteDrawListLayer",
          "SkiaGraphiteUsePersistentCache",
          "UseDynamicBackingAllocations",
          "GpuInitOptimization",
          "GpuPersistentCacheMetadata:preload_count/50",
          "IncreasedCmdBufferParseSlice",
          "Canvas2dDeferredFlush",
          "OnlyUseWindowResizeHelperOnResize",
          // Blink, page loads, startup, network, autofill & text
          "InhibitMessagePumpWakeupCounter",
          "StreamlineRendererInit",
          "PreferWarmRendererProcess",
          "LazyBlinkTimezoneInit",
          "LazyInitializeSpellcheckCharAttribute",
          "DeferHistoryBackendInit",
          "DeferSessionStorageScavengingOnStartup",
          "PrioritizeMainFrameNavigationNetworkResponse",
          "HttpCacheInitializeDiskCacheBackendEarly",
          "HttpCacheZstdCompression",
          "HttpCacheZstdDecompression",
          "SQLitePersistentCookieStoreEarlyInit:check_disk/true",
          "EarlyCookieLoadOnPreconnect",
          "CreateNetworkContextNonBlocking",
          "SpeculativeImageDecodes",
          "PreventDuplicateImageDecodes",
          "PreconnectManagerDirectFastPath",
          "AvoidEntryCreationForNoStore:AvoidEntryCreationForNoStoreCacheSize/40000",
          "HarfBuzzZeroCopyFontTable",
          "SkipInitialForcedScrollbar",
          "SimdutfBase64Encode",
          "CacheGurlSchemeIsHttpOrHttpsResult",
          "PMLoadingPageVoterV2",
          "AutofillFixIframeOwnership",
          "AutofillOptimizeIsNormalizedNameVariantOf",
          // Tab-close & background memory reclaim
          "BoostClosingTabs",
          "OffscreenCanvasPropagateVisibility",
          "WebGLDiscardBackBuffer",
          "WebGLDeleteBuffersInBackground",
      };
      const std::string cefJSFlags = command_line->GetSwitchValue("js-flags").ToString();
      const std::string forceTrials = command_line->GetSwitchValue("force-fieldtrials").ToString();
      const std::string forceTrialParams = command_line->GetSwitchValue("force-fieldtrial-params").ToString();
      std::string combinedJSFlags = cefJSFlags;
      for (const std::string& piece : extraJSFlags) {
        if (!piece.empty()) {
          combinedJSFlags += (combinedJSFlags.empty() ? "" : ",") + piece;
        }
      }
      const std::vector<const char*> perfFeatures(std::begin(k158PerfFeatures), std::end(k158PerfFeatures));
      enabled = dew::Append158PerfFeatures(std::move(enabled), cefEnabled, disabled, cefDisabled, forceTrials,
                                          forceTrialParams, combinedJSFlags, perfFeatures);
    }
    const auto nonEmptyEnv = [](const char* name) {
      const char* value = getenv(name);
      return value && *value;
    };
    enabled = dew::AppendChromiumMemoryFeatures(
        std::move(enabled), cefEnabled, disabled, cefDisabled, chromiumMajor, NSProcessInfo.processInfo.physicalMemory,
        dew::EngineExport("subframe_pa_cache_v1") != nullptr,
        {.disableAngle = no158Perf || nonEmptyEnv("DEW_ENGINE_NO_ANGLE_MEMORY_TRIM"),
         .disableSubframePA = nonEmptyEnv("DEW_ENGINE_NO_SUBFRAME_PA_CACHE"),
         .disableBackForwardCacheTuning = nonEmptyEnv("DEW_ENGINE_NO_LOW_RAM_BFCACHE"),
         .disableSpareRendererReclaim = nonEmptyEnv("DEW_ENGINE_NO_LOW_RAM_SPARE_RECLAIM"),
         .evictHiddenBackForwardCache = nonEmptyEnv("DEW_ENGINE_LOW_RAM_BFCACHE_EVICT_HIDDEN")});
    // Deprecated privacy/ad APIs disabled in Chrome 158 Stable, plus Chromium 158's emergency XML parser rollback
    // (bounded to major 158 so later Chromium versions keep their own default). Kept outside DEW_ENGINE_NO_158_PERF
    // so performance A/B runs never change XML parsing or privacy/ad API exposure.
    if (isChromium158OrNewer) {
      for (const char* off : dew::Chromium158CompatibilityDisabledFeatures(chromiumMajor)) {
        if (!listed(enabled, off) && !listed(cefEnabled, off) && !listedDisabled(disabled, off)) {
          disabled += std::string(disabled.empty() ? "" : ",") + off;
        }
      }
    }
    // Chromium patch 0041 hidden compositor parking is opt-in only (`DEW_ENGINE_PARK_COMPOSITOR=1`) until
    // BrowserCompositorMac::SetParentUiLayer's CHECK(new_parent_ui_layer->GetCompositor()) is handled for parked hosts;
    // Patch 0041's `dew_reclaim_browser_memory_v1` stays active independently after tab-close bursts.
    if (dew::ParkHiddenCompositorExported() && getenv("DEW_ENGINE_PARK_COMPOSITOR") &&
        !getenv("DEW_ENGINE_NO_PARK_COMPOSITOR")) {
      const char* customArgs = getenv("DEW_ENGINE_PARK_COMPOSITOR_ARGS");
      const std::string parkArgs = (customArgs && *customArgs) ? std::string(customArgs) : std::string("2,12");
      const std::string parkSwitch = PatchSwitch("park-hidden-compositor");
      if (!command_line->HasSwitch(parkSwitch)) {
        command_line->AppendSwitchWithValue(parkSwitch, parkArgs);
      }
      Log("engine: hidden compositor parking on (patch 0041, args=%s)",
          command_line->GetSwitchValue(parkSwitch).ToString().c_str());
    }
    // Chromium patch 0042: keep Dew's no-gesture autoplay on visible foreground tabs while blocking hidden background
    // tabs from autoplaying media/AudioContext and exempting themselves from background throttling & E-core QoS.
    // Gated on the engine export. Kill switch: DEW_ENGINE_NO_BLOCK_HIDDEN_AUTOPLAY=1.
    if (dew::BlockHiddenAutoplayExported() && !getenv("DEW_ENGINE_NO_BLOCK_HIDDEN_AUTOPLAY")) {
      g_blockHiddenAutoplay.store(true, std::memory_order_relaxed);
      const std::string blockSwitch = PatchSwitch("block-hidden-autoplay");
      if (!command_line->HasSwitch(blockSwitch)) {
        command_line->AppendSwitch(blockSwitch);
      }
      Log("engine: hidden autoplay blocking on (patch 0042)");
    }
    // Chromium patch 0053: a window or a screen to share is picked in macOS's own picker (SCContentSharingPicker), which
    // needs no Screen Recording permission on macOS 15+ and shows no "bypass the private window picker" alert. Chromium's
    // UseSCContentSharingPicker gives it a picker to open and makes every window / screen capture go through it, so it is
    // on exactly when the app picks sources (dew::DisplayCaptureSupported); otherwise CEF's own screen capture stays.
    if (dew::DisplayCaptureSupported() && !isDisabled("UseSCContentSharingPicker") &&
        !listed(enabled, "UseSCContentSharingPicker") && !listed(cefEnabled, "UseSCContentSharingPicker")) {
      enabled += std::string(enabled.empty() ? "" : ",") + "UseSCContentSharingPicker";
    }
    // Certificate Transparency is enforced, as in Chrome: a publicly trusted certificate must be logged. Chromium turns
    // the check on only in Google Chrome builds; the log list comes with the engine and the component updater keeps it
    // current (Chromium stops enforcing on its own if the list gets old).
    if (!isDisabled("CertificateTransparencyAskBeforeEnabling") && !listed(enabled, "CertificateTransparencyAskBeforeEnabling") &&
        !listed(cefEnabled, "CertificateTransparencyAskBeforeEnabling")) {
      enabled += std::string(enabled.empty() ? "" : ",") + "CertificateTransparencyAskBeforeEnabling";
    }
    g_keepSafeBrowsing = command_line->HasSwitch("safebrowsing-manual-download-blacklist");
    // CEF has already written --disable-features: Chromium features it turns off because they crash or break in an
    // embedder (on the 156 release engine GlicActorUi, AutofillActorMode, LensOverlay and KillOnInvalidNavigationHeaders;
    // 158 adds AperitifHelpers, whose helper apps Dew doesn't build, so no child process starts). Chromium keeps a
    // repeated switch's last value, so Dew's lists go after CEF's, never in their place (MergeFeatureList; CEF writes
    // none of the other three today, merged the same way in case it does). KillOnInvalidNavigationHeaders stays on, as
    // it was while Dew's list replaced CEF's: CEF turns it off for CefFrame::LoadRequest with custom headers, which Dew
    // never sends, and it is Chrome's check against a renderer adding headers to a navigation.
    enabled = MergeFeatureList(cefEnabled, enabled);
    disabled = dew::EnforceZstdDisablePairing(
        MergeFeatureList(cefDisabled, disabled, {"KillOnInvalidNavigationHeaders"}, /*isDisableList=*/true),
        enabled, /*zstdDefaultOn=*/isChromium158OrNewer);
    blinkDisabled =
        dew::MergeBlinkFeatureList(command_line->GetSwitchValue("disable-blink-features").ToString(), blinkDisabled);
    blinkEnabled =
        dew::MergeBlinkFeatureList(command_line->GetSwitchValue("enable-blink-features").ToString(), blinkEnabled);
    Log("engine: disable-features %s (CEF's: %s)", disabled.c_str(), cefDisabled.empty() ? "none" : cefDisabled.c_str());
    {
      // Which way extension workers get priority, for diagnostics and A/B runs (a test's control arm passes
      // --disable-features=DewExtensionLease: Chromium applies disabled features over enabled ones).
      auto on = [&](const std::string& name) { return listed(enabled, name) && !listedDisabled(disabled, name); };
      NSString* mode = on(leaseFeature) ? @"lease" : on("ExtensionServiceWorkerVoter") ? @"broad" : @"none";
      SetExtensionPriorityMode(mode);
      Log("engine: extension priority %s", mode.UTF8String);
    }
    // Each written once (CEF's value is in the merged list).
    const auto put = [&](const char* name, const std::string& value) {
      command_line->RemoveSwitch(name);
      if (!value.empty()) {
        command_line->AppendSwitchWithValue(name, value);
      }
    };
    put("disable-features", disabled);
    put("disable-blink-features", blinkDisabled);
    put("enable-features", enabled);
    put("enable-blink-features", blinkEnabled);
    std::string js = command_line->GetSwitchValue("js-flags").ToString();
    for (const std::string& piece : jsFlags) {
      if (!piece.empty()) {
        js += (js.empty() ? "" : ",") + piece;
      }
    }
    if (!js.empty()) {
      command_line->RemoveSwitch("js-flags");
      command_line->AppendSwitchWithValue("js-flags", js);
    }
    Log("engine: enable-features=%s", enabled.c_str());
    Log("engine: disable-features=%s", disabled.c_str());
    Log("engine: js-flags=%s", js.c_str());
  }

  void OnContextInitialized() override {
    LaunchMark("engine.contextInitialized");
    Log("OnContextInitialized");
    context_initialized_ = true;
    [[DewEngineCore current] globalContextDidInitialize];
    if (settings_.browserPipe) {
      BrowserPipe::Get()->Start();
    }
  }

  void OnScheduleMessagePumpWork(int64_t delay_ms) override { PumpScheduleWork(delay_ms); }

  CefRefPtr<CefClient> GetDefaultClient() override {
    // Browsers created by Chrome UI (extension chrome.tabs.create / windows.create, etc.).
    return Client::DefaultClient();
  }

  // Dew opened again on the same profile (a second process, e.g. `open -n`): the running one comes forward, as Chrome
  // does, but through the app's rules (AppActivation), and not when the new process was asked to stay behind
  // (`--background` from `dew`, `--no-activate` for dev instances, background test runs).
  bool OnAlreadyRunningAppRelaunch(CefRefPtr<CefCommandLine> command_line,
                                   const CefString& current_directory) override {
    const bool behind = command_line->HasSwitch("background") || command_line->HasSwitch("no-activate") ||
                        command_line->HasSwitch("e2e-background");
    dispatch_async(dispatch_get_main_queue(), ^{
      Log("opened again on this profile%s", behind ? ": stays behind (asked to)" : "");
      if (!behind) {
        DewActivateApp();
      }
    });
    return true;
  }

  bool context_initialized_ = false;

 private:
  DewEngineSettings* settings_;
  IMPLEMENT_REFCOUNTING(App);
};

class RequestContextHandler : public CefRequestContextHandler {
 public:
  // `key`: DewProfileContextKey of the profile (isolated id or the incognito key).
  explicit RequestContextHandler(NSString* key) : key_([key copy]) {}
  void OnRequestContextInitialized(CefRefPtr<CefRequestContext> request_context) override {
    Log("request context initialized: %s", request_context->GetCachePath().ToString().c_str());
    LaunchMark("engine.firstProfileInitialized");
    [[DewEngineCore current] profileContextDidInitialize:key_];
  }

 private:
  NSString* key_ = nil;
  IMPLEMENT_REFCOUNTING(RequestContextHandler);
};

NSString* LanguageList() {
  NSMutableArray* langs = [NSMutableArray array];
  for (NSString* l in [NSLocale preferredLanguages]) {
    NSString* tag = [l stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    if (![langs containsObject:tag]) {
      [langs addObject:tag];
    }
    NSString* base = [[tag componentsSeparatedByString:@"-"] firstObject];
    if (base.length && ![langs containsObject:base]) {
      [langs addObject:base];
    }
    if (langs.count >= 6) {
      break;
    }
  }
  if (!langs.count) {
    [langs addObjectsFromArray:@[ @"en-US", @"en" ]];
  }
  return [langs componentsJoinedByString:@","];
}

NSString* SafeProfileDirName(NSString* identifier) {
  // Stable, filesystem-safe directory name for an isolated profile id.
  const char* s = identifier.UTF8String;
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(s, (CC_LONG)strlen(s), digest);
  NSMutableString* hex = [NSMutableString stringWithString:@"Isolated-"];
  for (int i = 0; i < 12; ++i) {
    [hex appendFormat:@"%02x", digest[i]];
  }
  return hex;
}

}  // namespace

bool EngineIsShuttingDown() {
  return g_engineShuttingDown.load(std::memory_order_relaxed);
}

}  // namespace dew

NSString* DewProfileContextKey(DewProfileKind kind, NSString* profileID) {
  switch (kind) {
    case DewProfileKindIsolated:
      return [@"isolated:" stringByAppendingString:profileID ?: @"default"];
    case DewProfileKindIncognito:
      return [@"incognito:" stringByAppendingString:profileID ?: @"default"];
    default:
      return @"shared";
  }
}

BOOL DewBrowserIsInProfile(DewBrowser* browser, DewProfileKind kind, NSString* profileID) {
  if (browser.profileKind != kind) {
    return NO;
  }
  return kind == DewProfileKindShared || [browser.profileIdentifier ?: @"default" isEqualToString:profileID ?: @"default"];
}

// MARK: - DewEngineSettings

@implementation DewEngineSettings
- (instancetype)init {
  if ((self = [super init])) {
    _userDataDirectory = [NSURL fileURLWithPath:NSTemporaryDirectory()];
    _unpackedExtensions = @[];
    _extraSwitches = @{};
    _sandboxed = YES;
    // Off by default: with the proprietary-codec (non-official) CEF build, --remote-debugging-pipe on
    // fds 3/4 stops the network-service utility process from launching (pages never load). Opt in with
    // DEW_ENGINE_PIPE=1 for diagnostics, in a Debug build only (like DEW_ENGINE_NO_SANDBOX).
#if DEBUG
    _browserPipe = getenv("DEW_ENGINE_PIPE") != nullptr;
#else
    _browserPipe = NO;
#endif
    _chromeToolbar = NO;
  }
  return self;
}
@end

// MARK: - DewEngineCore

static DewEngineCore* g_engine = nil;

// MARK: - Cookie conversion helpers

namespace {
// CefBaseTime: microseconds since 1601-01-01 UTC. 0 == null.
CefBaseTime DewCookieTime(NSDate* date) {
  CefBaseTime t;
  t.val = (int64_t)llround((date.timeIntervalSince1970 + 11644473600.0) * 1000000.0);
  return t;
}

NSDate* DewCookieDate(const CefBaseTime& t) {
  return t.val == 0 ? nil : [NSDate dateWithTimeIntervalSince1970:(double)t.val / 1000000.0 - 11644473600.0];
}

DewCookie* DewCookieFromCef(const CefCookie& cookie) {
  DewCookie* c = [[DewCookie alloc] init];
  c.name = dew::ToNS(CefString(&cookie.name));
  c.value = dew::ToNS(CefString(&cookie.value));
  c.domain = dew::ToNS(CefString(&cookie.domain));
  c.path = dew::ToNS(CefString(&cookie.path));
  c.secure = cookie.secure != 0;
  c.httpOnly = cookie.httponly != 0;
  switch (cookie.same_site) {
    case CEF_COOKIE_SAME_SITE_NO_RESTRICTION:
      c.sameSite = DewCookieSameSiteNone;
      break;
    case CEF_COOKIE_SAME_SITE_LAX_MODE:
      c.sameSite = DewCookieSameSiteLax;
      break;
    case CEF_COOKIE_SAME_SITE_STRICT_MODE:
      c.sameSite = DewCookieSameSiteStrict;
      break;
    default:
      c.sameSite = DewCookieSameSiteUnspecified;
      break;
  }
  c.priority = cookie.priority == CEF_COOKIE_PRIORITY_LOW    ? DewCookiePriorityLow
               : cookie.priority == CEF_COOKIE_PRIORITY_HIGH ? DewCookiePriorityHigh
                                                             : DewCookiePriorityMedium;
  c.expires = cookie.has_expires ? DewCookieDate(cookie.expires) : nil;
  c.creation = DewCookieDate(cookie.creation);
  c.lastAccess = DewCookieDate(cookie.last_access);
  return c;
}
}  // namespace

// CefRegistrations of one profile's preference observers (dropped with the profile).
@interface DewPrefRegistrations : NSObject {
 @public
  std::vector<CefRefPtr<CefRegistration>> registrations;
}
@end
@implementation DewPrefRegistrations
@end

@implementation DewEngineCore {
  // WebKit routing's watch was on at some point this run: each frame's renderer is told the flag of now from then on.
  BOOL _protectedPlaybackWatchEverOn;
  int _drmWatchVersion;
  DewEngineSettings* _settings;
  CefRefPtr<dew::App> _app;
  NSMutableDictionary<NSNumber*, DewBrowser*>* _browsers;  // handleIdentifier -> browser (alive until closed)
  // A switch's stragglers: the last account's browsers still closing after its 5 s. Out of `_browsers` (never the next
  // account's pages: not listed, not in any profile), kept here until they close.
  NSMutableSet<DewBrowser*>* _closingAccountBrowsers;
  std::map<std::string, CefRefPtr<CefRequestContext>> _contexts;
  NSMutableSet<NSString*>* _deletedProfileFolders;  // `-setProfileFolder:deleted:`, as in "Deleted Profiles.plist"
  // Off-the-record contexts by ProfileKind.incognito id (a private page's tab id), each its own Chrome OTR profile;
  // released when their last browser closes. `readyKey` (id + serial) tells a context's initialization apart from a
  // released one's with the same id (a private page closed and reopened).
  struct IncognitoContext {
    CefRefPtr<CefRequestContext> context;
    NSString* __strong readyKey;
  };
  std::map<std::string, IncognitoContext> _incognitoContexts;
  NSInteger _incognitoSerial;
  NSInteger _incognitoCreated;
  NSInteger _incognitoReleased;
  NSMutableDictionary<NSString*, DewDownload*>* _downloads;  // by -downloadKeyForBrowser:item:
  NSTimer* _orphanedDownloadsTimer;
  std::map<std::pair<int, uint32_t>, CefRefPtr<CefDownloadItemCallback>> _webStoreDownloads;
  NSInteger _nextHandle;
  NSArray<DewUserScript*>* _userScripts;
  int _scriptsVersion;
  // The script list as built for _scriptsVersion: every frame that attaches gets a copy, so the
  // sources aren't converted UTF-8 → UTF-16 → UTF-8 again for each frame.
  CefRefPtr<CefListValue> _userScriptListCache;
  int _userScriptListCacheVersion;
  BOOL _shutDown;
  BOOL _pumpStarted;
  id _powerStateObserver;  // NSProcessInfoPowerStateDidChangeNotification → Energy Saver (ApplyEnergySaver)
  BOOL _quitting;
  BOOL _downloadCancellationDrained;
  BOOL _quitBrowsersClosed;
  double _quitStartedMs;
  double _quiescentSinceMs;
  BOOL _forcedWindowClose;
  BOOL _forcedWidgetClose;
  double _widgetsSeenSinceMs;
  NSUInteger _settleGeneration;  // quit: one per start of the quiet stretch; a round trip from an older one doesn't count
  int _settleRoundTrips;         // quit: IO round trips back in the current quiet stretch
  double _suppressPostInstallTabsUntilMs;
  // An import's installs (extension id -> until, ms): its own pages from queueing to 10 s after it's in; websites and
  // blank pages only from the store's answer to 10 s after it's in.
  NSMutableDictionary<NSString*, NSNumber*>* _quietInstallPagesUntilMs;
  NSMutableDictionary<NSString*, NSNumber*>* _quietInstallSitesUntilMs;
  NSMutableSet<NSString*>* _initializedIsolatedProfiles;
  NSMutableSet<NSString*>* _initializedContextKeys;                            // DewProfileContextKey
  NSMutableDictionary<NSString*, NSMutableArray<void (^)(void)>*>* _whenContextReady;
  // Account data (`DewEngineSettings.accountProfile`): the open account's profiles, its shared profile's context (not
  // Chromium's global one) and that context's readiness key, new for each account opened, so a late "initialized" of
  // the one before is told apart.
  NSString* _accountProfile;  // nil with account data: none open (between the two halves of a switch)
  BOOL _accountMode;
  BOOL _singleProfileBoot;      // patch 0048: initial account booted directly as Chromium's global profile
  BOOL _globalProfileReleased;  // patch 0048: initial global profile was released on account switch
  CefRefPtr<CefRequestContext> _accountContext;
  NSString* _accountContextKey;
  NSInteger _accountSerial;
  // `switchProfilesToDirectory:`: the last account's browsers are closing (no browser is made meanwhile).
  BOOL _switching;
  double _switchStartedMs;
  double _switchQuiescentSinceMs;
  BOOL _switchForcedWindowClose;
  NSArray<DewExtensionInfo*>* _extensions;
  NSMutableDictionary<NSString*, DewPrefRegistrations*>* _chromiumUIWatches;  // readiness key → UI pref observers
  NSSet<NSString*>* _passwordSavingControllers;  // `-checkPasswordSavingControllers`
  BOOL _passwordSavingCheckPending;
  NSMutableArray<DewBrowser*>* _pendingUnparentedBrowsers;
  // FedCM's IdP pop-up Chromium is opening (`noteFedCmPopupURL:opener:`): its origin, the asking page, and when.
  NSURL* _fedcmPopupURL;
  __weak DewBrowser* _fedcmPopupOpener;
  double _fedcmPopupAtMs;
  // Contents sizes Chromium-made browsers asked for before they were adopted (`contentsBoundsRequested:…`), by CEF id.
  NSMutableDictionary<NSNumber*, NSValue*>* _pendingContentsSizes;
}

- (void)setDelegate:(id<DewEngineDelegate>)delegate {
  _delegate = delegate;
  if (!delegate || _pendingUnparentedBrowsers.count == 0) {
    return;
  }
  NSArray<DewBrowser*>* pending = [_pendingUnparentedBrowsers copy];
  [_pendingUnparentedBrowsers removeAllObjects];
  for (DewBrowser* b in pending) {
    if (!b.isClosed) {
      [delegate engine:self
          didCreateUnparentedBrowser:b
                         disposition:b.foreignWindowIsPopup ? DewDispositionNewPopup : DewDispositionNewForegroundTab];
    }
  }
}

+ (DewEngineCore*)current {
  return g_engine;
}

+ (DewEngineCore*)sharedIfStarted {
  return g_engine;
}

static BOOL (^g_appMayActivate)(void);
static void (^g_activateApp)(void);

BOOL DewAppMayActivate(void) {
  return g_appMayActivate ? g_appMayActivate() : YES;
}

void DewActivateApp(void) {
  if (g_activateApp) {
    g_activateApp();
  } else {
    [NSApp activateIgnoringOtherApps:YES];
  }
}

+ (void)setAppActivationPolicyMayActivate:(BOOL (^)(void))mayActivate activate:(void (^)(void))activate {
  g_appMayActivate = [mayActivate copy];
  g_activateApp = [activate copy];
}

+ (void)setPictureInPictureCornerRadius:(CGFloat)radius continuous:(BOOL)continuous {
  dew::g_pipCornerRadius = radius;
  dew::g_pipCornersContinuous = continuous;
}

+ (BOOL)setPictureInPictureCloseHandler:(BOOL (^)(BOOL, dispatch_block_t))handler {
  static auto set = (void (*)(bool (*)(bool)))dew::EngineExport("set_pip_window_ui_exit_hook_v1");
  static void* proceed = dew::EngineExport("pip_window_ui_exit_proceed_v1");
  if (!set || !proceed) {
    return NO;
  }
  dew::g_pipCloseHandler = [handler copy];
  set(handler ? &dew::PictureInPictureCloseAsked : nullptr);
  return YES;
}

+ (void)setLogSizeLimitForTesting:(NSInteger)bytes {
  dew::SetLogLimitForTesting((off_t)bytes);
}

+ (BOOL)siteNotificationsUseUserNotifications {
  return dew::g_siteNotificationsUseUN;
}

+ (void)logLine:(NSString*)line {
  dew::Log("%s", line.UTF8String ?: "");
}

+ (void)logLineForTesting:(NSString*)line {
  dew::Log("%s", line.UTF8String ?: "");
}

+ (NSString*)logAddressForTesting:(NSString*)address offTheRecord:(BOOL)offTheRecord fullAddress:(BOOL)fullAddress {
  return dew::ToNS(dew::LogAddressForm(dew::ToStd(address), offTheRecord, fullAddress));
}

+ (NSString*)logFileForTesting:(NSString*)path offTheRecord:(BOOL)offTheRecord fullPath:(BOOL)fullPath {
  return dew::ToNS(dew::LogFileForm(dew::ToStd(path), offTheRecord, fullPath));
}

+ (BOOL)logKeepsFullAddresses {
  return dew::kEngineLogFullAddresses;
}

// Read Chromium's major version from the bundled CEF framework's Info.plist first so NewerEngineGuard never dlopens
// the ~230 MB framework before the early launch window is painted on screen; fall back to cef_version_info(4) if the
// plist is unavailable (e.g. unit test hosts).
+ (NSInteger)chromiumMajorVersion {
  NSAssert(NSThread.isMainThread, @"the CEF framework loads on the main thread");
  id raw = dew::CEFInfoDictionary()[@"CFBundleShortVersionString"];
  if ([raw isKindOfClass:NSString.class]) {
    const NSInteger major = [(NSString*)raw integerValue];
    if (major > 0) {
      return major;
    }
  }
  return dew::LoadLibraryOnce() ? cef_version_info(4) : 0;
}

+ (NSString*)chromiumVersion {
  NSAssert(NSThread.isMainThread, @"the CEF framework loads on the main thread");
  if (!dew::LoadLibraryOnce()) {
    return @"";
  }
  return [NSString stringWithFormat:@"%d.%d.%d.%d", cef_version_info(4), cef_version_info(5), cef_version_info(6),
                                    cef_version_info(7)];
}

+ (DewEngineCore*)startWithSettings:(DewEngineSettings*)settings exitCode:(int*)exitCode {
  NSAssert(NSThread.isMainThread, @"DewEngineCore must start on the main thread");
  if (g_engine) {
    return g_engine;
  }
  if (exitCode) {
    *exitCode = 0;
  }
  dew::g_engineShuttingDown.store(false, std::memory_order_relaxed);
  [[NSFileManager defaultManager] createDirectoryAtURL:settings.userDataDirectory
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];
  // Diagnostics toggles (bisecting engine issues without rebuilding).
  if (getenv("DEW_ENGINE_NO_PIPE")) {
    settings.browserPipe = NO;
  }
  if (getenv("DEW_ENGINE_TOOLBAR")) {
    settings.chromeToolbar = YES;
  }
#if DEBUG
  if (getenv("DEW_ENGINE_NO_SANDBOX")) {
    settings.sandboxed = NO;
  }
#else
  // Release builds always run pages in Chromium's sandbox (EngineWiring drops the switches that turn it off).
  settings.sandboxed = YES;
#endif
  DewEngineCore* engine = [[DewEngineCore alloc] initWithSettings:settings];
  g_engine = engine;

  dew::LaunchMark("engine.frameworkLoadStart");
  const bool frameworkLoaded = dew::LoadLibraryOnce();
  dew::LaunchMark("engine.frameworkLoaded");
  if (!frameworkLoaded) {
    dew::Log("failed to load the CEF framework");
    g_engine = nil;
    return nil;
  }
  if (settings.frameworkLoaded) {
    settings.frameworkLoaded();
  }

  if (settings.browserPipe) {
    dew::BrowserPipe::Get()->Prepare();
  }

  // Minimal argv: every switch is added explicitly in OnBeforeCommandLineProcessing so that app-level
  // flags (--user-data-dir, --e2e-output, ...) are never interpreted by Chromium.
  static char arg0[PATH_MAX];
  strlcpy(arg0, NSProcessInfo.processInfo.arguments.firstObject.UTF8String ?: "Dew", sizeof(arg0));
  static char* argv[] = {arg0, nullptr};
  CefMainArgs main_args(1, argv);

  // CEF compares cache_path against the resolved root (e.g. /tmp → /private/tmp); resolve symlinks first or
  // Chromium silently falls back to in-memory storage.
  char resolved[PATH_MAX];
  NSString* root = realpath(settings.userDataDirectory.fileSystemRepresentation, resolved)
                       ? [NSString stringWithUTF8String:resolved]
                       : settings.userDataDirectory.path;
  CefSettings cs;
  cs.no_sandbox = settings.sandboxed ? 0 : 1;
  cs.external_message_pump = 1;
  cs.multi_threaded_message_loop = 0;
  cs.persist_session_cookies = 1;
  CefString(&cs.root_cache_path) = dew::ToStd(root);
  const bool singleProfileBoot = settings.accountProfile != nil && dew::ReleaseGlobalRequestContextSupported() &&
                                 dew::OffTheRecordOfProfileSupported() && !getenv("DEW_NO_SINGLE_PROFILE_BOOT");
  engine->_singleProfileBoot = singleProfileBoot;
  if (settings.keychainServiceName.length && settings.keychainAccountName.length) {
    CefString(&cs.keychain_service_name) = dew::ToStd(settings.keychainServiceName);
    CefString(&cs.keychain_account_name) = dew::ToStd(settings.keychainAccountName);
  }
  if (settings.accountProfile) {
    if (singleProfileBoot) {
      CefString(&cs.cache_path) = dew::ToStd([root stringByAppendingPathComponent:settings.accountProfile]);
    }
    // Without patch 0048, Chromium's global profile stays unbacked on disk and each account loads via CreateContext.
  } else {
    CefString(&cs.cache_path) = dew::ToStd([root stringByAppendingPathComponent:@"Default"]);
  }
  CefString(&cs.locale) = dew::ToStd([[NSLocale preferredLanguages] firstObject] ?: @"en-US");
  CefString(&cs.accept_language_list) = dew::ToStd(dew::LanguageList());
  CefString(&cs.log_file) = dew::ToStd([root stringByAppendingPathComponent:@"chromium.log"]);
  cs.log_severity = getenv("DEW_ENGINE_MEDIA_LOG") ? LOGSEVERITY_VERBOSE
                    : getenv("DEW_ENGINE_VERBOSE")  ? LOGSEVERITY_INFO
                                                       : LOGSEVERITY_WARNING;
  cs.background_color = dew::PageBaseColor();
  if (settings.remoteDebuggingPort > 0) {
    cs.remote_debugging_port = (int)settings.remoteDebuggingPort;
  }

  // launchd gives GUI apps a soft limit of 256 file descriptors. Every renderer/GPU/utility child, mojo channel,
  // shared-memory region and socket costs descriptors in the browser process, so a few dozen tabs exhaust it and new
  // tabs silently never load (seen under stress). Raise it like Chrome does (children inherit the limit).
  struct rlimit rl;
  if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
    const rlim_t before = rl.rlim_cur;
    const rlim_t want = rl.rlim_max == RLIM_INFINITY ? 16384 : MIN(rl.rlim_max, (rlim_t)16384);
    if (rl.rlim_cur < want) {
      rl.rlim_cur = want;
      if (setrlimit(RLIMIT_NOFILE, &rl) != 0) {
        rl.rlim_cur = OPEN_MAX;  // older kernels cap the soft limit at OPEN_MAX
        setrlimit(RLIMIT_NOFILE, &rl);
      }
    }
    getrlimit(RLIMIT_NOFILE, &rl);
    dew::Log("file descriptor limit %llu -> %llu", (unsigned long long)before, (unsigned long long)rl.rlim_cur);
  }

  dew::LaunchMark("engine.settingsMade");
  dew::InstallAppsFolderIconGuard();
  dew::InstallPictureInPictureCorners();
  dew::InstallOneTimeCodeAnchorFix();
  dew::RemoveDeletedProfileFolders([engine accountFilesPath], root, settings.accountProfile);
  NSArray* patches = dew::ChromiumPatches();
  // With patch 0002 active, Chromium never writes session files; skip the recursive launch directory scan.
  if (![patches containsObject:@"0002-no-session-restore"]) {
    dew::DropChromiumSessions(root, nil);
  }
  dew::LaunchMark("engine.foldersTidied");
  // Chromium deletes chromium.log when it starts (chrome_main_delegate.cc InitLogging, DELETE_OLD_LOG_FILE): the last
  // run's is kept as chromium.previous.log, so the log of a run that crashed is still there after the relaunch. (A second
  // copy on the profile never gets here: main.swift, ProfileLock.)
  rename([root stringByAppendingPathComponent:@"chromium.log"].fileSystemRepresentation,
         [root stringByAppendingPathComponent:@"chromium.previous.log"].fileSystemRepresentation);
  dew::Log("Chromium patches in the CEF framework: %s", patches.count ? [patches componentsJoinedByString:@", "].UTF8String
                                                                      : "none (stock CEF: a second Chrome-created tab can crash)");
  if (!dew::DownloadDangerSupported()) {
    dew::Log("download warnings: no patch 0007 exports; Chrome's download bubble shows them unless patch 0008 hides it");
  }
  if (![patches containsObject:@"0019-chrome-windows-without-top-ui"]) {
    dew::Log("Chrome's own windows: no patch 0019; their tab strip and toolbar are kept out of adopted pages by insets");
  }
  if (![patches containsObject:@"0064-dew-pages-are-normal-windows"]) {
    dew::Log("extension window types: no patch 0064; extensions see Dew's pages as popup windows outside hosted popups");
  }
  if (!dew::PageDiscard().discard) {
    dew::Log("page discard: no patch 0009 exports; hidden pages are freed by closing their browser (they reopen at their URL)");
  }
  dew::PreparePasskeyDialog();
  dew::InstallPasskeyStoreHandler(settings.passkeyStore);
  // Patch 0038: Chromium's banners go through UNUserNotificationCenter, whose delegate is one per process; the app's
  // becomes it before Chromium's service starts, and Chromium shares it (see DewEngineSettings).
  if (settings.notificationCenterDelegate) {
    void* handle = dew::FrameworkImage();
    if (handle && dew::EngineExport(handle, "mac_notifications_un_v1")) {
      UNUserNotificationCenter.currentNotificationCenter.delegate = settings.notificationCenterDelegate;
      dew::g_siteNotificationsUseUN = true;
      dew::Log("notifications: sites' banners through UNUserNotificationCenter (patch 0038), app delegate installed");
    } else {
      dew::Log("notifications: no patch 0038; sites' banners through NSUserNotificationCenter");
    }
  }
  const bool has_patch_0022 = [patches containsObject:@"0022-external-message-pump-returns-when-idle"];
  dew::PumpInstall(has_patch_0022);
  engine->_app = new dew::App(settings);
  const double t0 = dew::NowMs();
  dew::LaunchMark("engine.cefInitializeStart");
  const bool initialized = CefInitialize(main_args, cs, engine->_app.get(), nullptr);
  dew::LaunchMark("engine.cefInitializeDone");
  if (!initialized) {
    int code = CefGetExitCode();
    dew::Log("CefInitialize failed (exit code %d)", code);
    if (exitCode) {
      *exitCode = code;
    }
    g_engine = nil;
    return nil;
  }
  if (!settings.deferMessagePumpStart) {
    engine->_pumpStarted = YES;
    dew::PumpSetRunning(true);
  }
  dew::InstallExtensionPopupHandler();
  dew::InstallSiteQuestionHandlers();
  dew::InstallPasskeyDialogHandler();
  dew::InstallDisplayCaptureHandler();
  dew::InstallFedCmRoomHandler();
  // DevTools docks in its page's own window (patch 0057), before anything can open it.
  dew::EnableDevToolsDock();
  // Before any page or extension can ask: with patch 0032 Chrome's extension confirmations come to Dew from the start
  // (the extension system itself warms up a moment later; nothing presses Chrome's dialogs).
  DewInstallExtensionPromptHandler(engine);
  // Before any extension can attach chrome.debugger: every session is told from the start (patch 0075).
  DewInstallExtensionDebuggerHandler(engine);
  // Start loading the open account's Chromium profile right after CefInitialize so its async IO overlaps with
  // AppDelegate and MainWindowController setup instead of waiting until the first tab is created.
  if (engine->_accountProfile) {
    (void)[engine accountContext];
  }
  dew::Log("CefInitialize ok in %.1f ms (sandbox=%d pipe=%d)", dew::NowMs() - t0, settings.sandboxed,
          dew::BrowserPipe::Get()->IsReady());
  dew::LaunchMark("engine.coreStarted");
  return engine;
}

- (instancetype)initWithSettings:(DewEngineSettings*)settings {
  if ((self = [super init])) {
    _settings = settings;
    _accountProfile = [settings.accountProfile copy];
    _accountMode = settings.accountProfile != nil;
    _browsers = [NSMutableDictionary dictionary];
    _downloads = [NSMutableDictionary dictionary];
    _nextHandle = 1;
    _userScripts = @[];
    _extensions = @[];
  }
  return self;
}

- (DewEngineSettings*)settings {
  return _settings;
}

- (NSURL*)userDataDirectory {
  return _settings.userDataDirectory;
}

- (NSString*)accountProfile {
  return _accountProfile;
}

- (NSString*)resolvedRoot {
  char resolved[PATH_MAX];
  return realpath(_settings.userDataDirectory.fileSystemRepresentation, resolved) ? [NSString stringWithUTF8String:resolved]
                                                                                  : _settings.userDataDirectory.path;
}

- (NSString*)sharedProfilePath {
  return [[self resolvedRoot] stringByAppendingPathComponent:_accountProfile ?: @"Default"];
}

- (NSString*)accountFilesPath {
  if (_accountMode && !_accountProfile) {
    return nil;  // no account open: nothing of anyone's is written
  }
  return _accountProfile ? [self sharedProfilePath] : [self resolvedRoot];
}

/// Account data, between a switch's two halves: no account's profiles are open, and none may be made (a context made
/// now would be the last account's, or the next one's before it opened).
- (BOOL)noAccountOpen {
  return _accountMode && !_accountProfile;
}

/// An isolated profile's folder name: the open account's own (`<account>.Isolated-…`) with account data.
- (NSString*)isolatedProfileFolderName:(NSString*)profileID {
  NSString* name = dew::SafeProfileDirName(profileID ?: @"default");
  return _accountProfile ? [NSString stringWithFormat:@"%@.%@", _accountProfile, name] : name;
}

/// The open account's shared profile (account data only), made when first asked for: Chrome loads it asynchronously
/// (`whenProfileReady:`). With patch 0048 single-profile boot, binds directly to Chromium's initial global context.
- (CefRefPtr<CefRequestContext>)accountContext {
  if (!_accountContext && _accountProfile) {
    if (_singleProfileBoot && !_globalProfileReleased) {
      if (CefRefPtr<CefRequestContext> globalCtx = CefRequestContext::GetGlobalContext()) {
        _accountContext = globalCtx;
        _accountContextKey = [NSString stringWithFormat:@"account#%ld", (long)++_accountSerial];
        if (g_globalContextReady) {
          if (!_initializedContextKeys) {
            _initializedContextKeys = [NSMutableSet set];
          }
          [_initializedContextKeys addObject:_accountContextKey];
        }
        dew::LaunchMark("engine.accountContextMade");
        dew::Log("account profile opened (single-profile global): %s", _accountProfile.UTF8String);
        return _accountContext;
      }
      dew::Log("account profile single-profile boot: global context unavailable for %s, falling back to CreateContext",
              _accountProfile.UTF8String);
    }
    _accountContextKey = [NSString stringWithFormat:@"account#%ld", (long)++_accountSerial];
    CefRequestContextSettings rs;
    CefString(&rs.cache_path) = dew::ToStd([self sharedProfilePath]);
    rs.persist_session_cookies = 1;
    const bool marks = dew::LaunchMarksOn();
    dew::LaunchMark("engine.accountContextStart");
    const double made0 = marks ? dew::NowMs() : 0;
    _accountContext = CefRequestContext::CreateContext(rs, new dew::RequestContextHandler(_accountContextKey));
    if (marks) {
      dew::LaunchNoteContextMade(dew::NowMs() - made0);
    }
    dew::LaunchMark("engine.accountContextMade");
    dew::Log("account profile opened: %s", _accountProfile.UTF8String);
  }
  return _accountContext;
}

/// A context of a profile no longer open (another account's, let go by `switchProfilesToDirectory:`): what Chrome makes
/// in it is never shown.
- (BOOL)isStaleRequestContext:(CefRefPtr<CefRequestContext>)context {
  if (!_accountProfile || !context || (context->IsGlobal() && !_singleProfileBoot)) {
    return NO;
  }
  std::string path = context->GetCachePath().ToString();
  if (path.empty()) {
    return NO;  // off the record: its pages close with the switch
  }
  NSString* name = dew::ToNS(path).lastPathComponent;
  if (dew::IsOffTheRecordCachePath(path)) {
    name = dew::ToNS(path).stringByDeletingLastPathComponent.lastPathComponent;  // a private page's: its profile's
  }
  return ![name isEqualToString:_accountProfile] && ![name hasPrefix:[_accountProfile stringByAppendingString:@"."]];
}

- (NSString*)versionDescription {
  return [NSString stringWithFormat:@"Chromium %d.%d.%d.%d (CEF %s)", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR,
                                    CHROME_VERSION_BUILD, CHROME_VERSION_PATCH, CEF_VERSION];
}

- (BOOL)isShutDown {
  return _shutDown;
}

- (void)startMessagePump {
  if (_shutDown || _quitting || _pumpStarted) {
    return;
  }
  _pumpStarted = YES;
  dew::PumpSetRunning(true);
}

- (void)pumpLaunchWork {
  [self pumpLaunchWorkWithBudgetMs:10.0];
}

- (void)pumpLaunchWorkWithBudgetMs:(double)maxMs {
  if (_shutDown || _quitting || !_pumpStarted || maxMs <= 0) {
    return;
  }
  dew::PumpLaunchKick(maxMs);
}

- (BOOL)pumpUntilAccountProfileReadyWithBudgetMs:(double)maxMs {
  if (!_accountProfile || [self noAccountOpen]) {
    return YES;
  }
  if (_shutDown || _quitting) {
    return NO;
  }
  (void)[self accountContext];
  NSString* key = _accountContextKey;
  if (!key || [_initializedContextKeys containsObject:key]) {
    return YES;
  }
  if (!_pumpStarted) {
    return NO;
  }
  __weak DewEngineCore* weakSelf = self;
  dew::PumpUntil(maxMs, ^bool {
    DewEngineCore* s = weakSelf;
    return !s || s->_shutDown || s->_quitting || [s->_initializedContextKeys containsObject:key];
  });
  return !_shutDown && !_quitting && [_initializedContextKeys containsObject:key];
}

- (BOOL)holdsPageFocus {
  return dew::DewPageFocusHeld();
}

- (BOOL)canDiscardPages {
  const dew::PageDiscardExports& e = dew::PageDiscard();
  return !_shutDown && e.supported && e.supported();
}

- (BOOL)canKeepPopupsInPage {
  return !_shutDown && dew::PopupsInPage().hold;
}

- (BOOL)extensionsSeePrivatePages {
  return dew::ExtensionsSeePrivatePages();
}

- (BOOL)canReadPageContent {
  return !_shutDown && dew::PageContent().get;
}

- (NSInteger)nextHandleIdentifier {
  return _nextHandle++;
}

// MARK: Profiles

- (CefRefPtr<CefRequestContext>)requestContextForKind:(DewProfileKind)kind profileID:(NSString*)profileID {
  if ([self noAccountOpen]) {
    // Every caller treats no context as nothing to do (cookies, settings: none; a browser: closed, never made).
    dew::Log("no account's profiles are open: no %s context", DewProfileContextKey(kind, profileID).UTF8String);
    return nullptr;
  }
  switch (kind) {
    case DewProfileKindShared:
      return _accountProfile ? [self accountContext] : CefRequestContext::GetGlobalContext();
    case DewProfileKindIncognito: {
      std::string key = dew::ToStd(profileID ?: @"default");
      auto it = _incognitoContexts.find(key);
      if (it != _incognitoContexts.end()) {
        return it->second.context;
      }
      // CEF creates a new off-the-record Chrome profile for this context alone (ChromeBrowserContext::ProfileCreated →
      // Profile::OTRProfileID::CreateUniqueForCEF): its own storage partition, network context and cookie jar;
      // destroyed with the context. Its parent is its workspace's profile, whose extensions (allowed in incognito) run
      // on it, as Chrome's incognito is a profile's: an isolated one (`profileID` "<parent>/<page>") or the shared one,
      // the open account's with account data. Patch 0010 takes the parent from a cache_path in its folder (nothing is
      // written there; the serial keeps a page closed and reopened apart from its last context). Without the patch,
      // and for the shared profile without account data, the parent is the global profile (empty cache_path;
      // `Default`, whoever's account is open).
      NSString* readyKey = [NSString stringWithFormat:@"%@#%ld", DewProfileContextKey(kind, profileID), (long)++_incognitoSerial];
      CefRequestContextSettings rs;
      NSString* parent = dew::OffTheRecordParentID(profileID);
      if ((parent || _accountProfile) && dew::OffTheRecordOfProfileSupported()) {
        // The parent's context is made first: CEF's keep-alive on it, not the private page's load, keeps it loaded.
        NSString* folder;
        if (parent) {
          [self requestContextForKind:DewProfileKindIsolated profileID:parent];
          folder = [[self resolvedRoot] stringByAppendingPathComponent:[self isolatedProfileFolderName:parent]];
        } else {
          [self accountContext];
          folder = [self sharedProfilePath];
        }
        NSString* name = [NSString stringWithFormat:@"%@%ld", dew::kOffTheRecordFolderPrefix, (long)_incognitoSerial];
        CefString(&rs.cache_path) = dew::ToStd([folder stringByAppendingPathComponent:name]);
      }
      CefRefPtr<CefRequestContext> ctx = CefRequestContext::CreateContext(rs, new dew::RequestContextHandler(readyKey));
      _incognitoContexts[key] = IncognitoContext{ctx, readyKey};
      _incognitoCreated++;
      dew::Log("incognito context %s created (%zu live)", key.c_str(), _incognitoContexts.size());
      return ctx;
    }
    case DewProfileKindIsolated: {
      std::string key = dew::ToStd(profileID ?: @"default");
      auto it = _contexts.find(key);
      if (it != _contexts.end()) {
        return it->second;
      }
      NSString* dir = [[self resolvedRoot] stringByAppendingPathComponent:[self isolatedProfileFolderName:profileID]];
      CefRequestContextSettings rs;
      CefString(&rs.cache_path) = dew::ToStd(dir);
      rs.persist_session_cookies = 1;
      const bool marks = dew::LaunchMarksOn();
      dew::LaunchMark("engine.firstIsolatedContextStart");
      const double made0 = marks ? dew::NowMs() : 0;
      CefRefPtr<CefRequestContext> ctx =
          CefRequestContext::CreateContext(rs, new dew::RequestContextHandler(DewProfileContextKey(kind, profileID)));
      if (marks) {
        dew::LaunchNoteContextMade(dew::NowMs() - made0);
      }
      dew::LaunchMark("engine.firstIsolatedContextMade");
      _contexts[key] = ctx;
      return ctx;
    }
  }
  return CefRequestContext::GetGlobalContext();
}

- (CefRefPtr<CefRequestContext>)existingRequestContextForKind:(DewProfileKind)kind profileID:(NSString*)profileID {
  if (kind == DewProfileKindIncognito) {
    auto it = _incognitoContexts.find(dew::ToStd(profileID ?: @"default"));
    return it != _incognitoContexts.end() ? it->second.context : nullptr;
  }
  return [self requestContextForKind:kind profileID:profileID];
}

- (void)setProfileFolder:(NSString*)profileID deleted:(BOOL)deleted {
  NSString* name = dew::SafeProfileDirName(profileID ?: @"default");
  if ([_deletedProfileFolders containsObject:name] == deleted) {
    return;
  }
  if (!_deletedProfileFolders) {
    _deletedProfileFolders = [NSMutableSet set];
  }
  if (deleted) {
    [_deletedProfileFolders addObject:name];
  } else {
    [_deletedProfileFolders removeObject:name];
  }
  if ([self noAccountOpen]) {
    return;
  }
  NSString* list = [[self accountFilesPath] stringByAppendingPathComponent:dew::kDeletedProfileFolders];
  [NSFileManager.defaultManager createDirectoryAtPath:[self accountFilesPath] withIntermediateDirectories:YES attributes:nil error:nil];
  if (_deletedProfileFolders.count) {
    [_deletedProfileFolders.allObjects writeToFile:list atomically:YES];
  } else {
    [NSFileManager.defaultManager removeItemAtPath:list error:nil];
  }
}

/// The key `profileContextDidInitialize:` reports for this profile's current context (creates it if needed).
- (NSString*)readinessKeyForKind:(DewProfileKind)kind profileID:(NSString*)profileID {
  [self requestContextForKind:kind profileID:profileID];
  if (kind == DewProfileKindIncognito) {
    return _incognitoContexts[dew::ToStd(profileID ?: @"default")].readyKey;
  }
  if (kind == DewProfileKindShared && _accountProfile) {
    return _accountContextKey;
  }
  return DewProfileContextKey(kind, profileID);
}

- (NSInteger)liveIncognitoContextCount {
  return (NSInteger)_incognitoContexts.size();
}

/// A browser of an off-the-record context closed: once no browser of that context is left, the engine drops its
/// reference and CEF destroys the OTR profile when the last Chromium reference goes (cookies, cache and storage live
/// in memory only: this is where a private page's data disappears, and memory doesn't grow with closed pages).
/// Once quit has begun the reference stays: quit closes every browser at once, and the last one of a private profile
/// would drop it while Chromium may still hold a page of it (its WebContents go after the Browser), which CHECKs in
/// `~WebContentsOfBrowserContext`. Kept, it goes in `shutdownFinish`, with the others, once no page is left.
- (void)releaseIncognitoContextIfUnused:(NSString*)profileID {
  __weak DewEngineCore* weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    DewEngineCore* s = weakSelf;
    if (!s || s->_shutDown) {
      return;
    }
    if (s->_quitting) {
      dew::Log("incognito context %s kept for shutdown (quit began)", profileID.UTF8String);
      return;
    }
    for (DewBrowser* b in s->_browsers.allValues) {
      if (DewBrowserIsInProfile(b, DewProfileKindIncognito, profileID)) {
        return;
      }
    }
    auto it = s->_incognitoContexts.find(dew::ToStd(profileID ?: @"default"));
    if (it == s->_incognitoContexts.end()) {
      return;
    }
    NSString* readyKey = it->second.readyKey;
    [s forgetChromiumUIWatch:readyKey];
    s->_incognitoContexts.erase(it);
    s->_incognitoReleased++;
    [s->_initializedContextKeys removeObject:readyKey];
    [s->_whenContextReady removeObjectForKey:readyKey];
    [s forgetMediaOriginsOfPrivateProfile:profileID];
    dew::Log("incognito context %s released (%zu live)", profileID.UTF8String, s->_incognitoContexts.size());
  });
}

- (NSArray<NSString*>*)loadedIsolatedProfileIDs {
  NSMutableArray* ids = [NSMutableArray array];
  for (const auto& it : _contexts) {
    NSString* profileID = dew::ToNS(it.first);
    // A deleted one isn't kept up to date (its extensions): touching it would bring its data back.
    if ([_initializedIsolatedProfiles containsObject:profileID] &&
        ![_deletedProfileFolders containsObject:dew::SafeProfileDirName(profileID)]) {
      [ids addObject:profileID];
    }
  }
  return ids;
}

// A request context created with CefRequestContext::CreateContext initializes asynchronously (Chrome creates the
// profile on disk / loads it) and CefBrowserView::CreateBrowserView returns null until then ("Uninitialized
// context"): created before then, the first page of a separate-cookies (or private) workspace would be a browser that
// never exists. Creations wait for OnRequestContextInitialized instead.
- (void)whenProfileReady:(DewProfileKind)kind profileID:(NSString*)profileID run:(void (^)(void))block {
  if ([self noAccountOpen]) {
    return;  // its browser was closed, never made (`createBrowserWithURL:`)
  }
  if (kind == DewProfileKindShared && !_accountProfile) {
    block();
    return;
  }
  NSString* key = [self readinessKeyForKind:kind profileID:profileID];  // creates the context if needed
  if ([_initializedContextKeys containsObject:key]) {
    block();
    return;
  }
  if (!_whenContextReady) {
    _whenContextReady = [NSMutableDictionary dictionary];
  }
  if (!_whenContextReady[key]) {
    _whenContextReady[key] = [NSMutableArray array];
  }
  [_whenContextReady[key] addObject:[block copy]];
}

// MARK: Energy Saver

// Chromium's Energy Saver ("battery saver") caps every page at 30 frames a second (StartThrottlingAllFrameSinks), and by
// default — Chrome's "below 20 %" — turns itself on whenever the Mac runs on battery under 20 %: scrolling then shows a
// quarter of a ProMotion display's frames. Dew's rule instead: no cap of its own, only
// while macOS Low Power Mode is on. The state is a Local State preference (0 = off, 3 = on); a managed policy wins.
static const char kEnergySaverState[] = "performance_tuning.battery_saver_mode.state";

static void ApplyEnergySaver() {
  if (!CefCurrentlyOn(TID_UI)) {
    return;
  }
  const char* kState = kEnergySaverState;
  CefRefPtr<CefPreferenceManager> prefs = CefPreferenceManager::GetGlobalPreferenceManager();
  static BOOL managedLogged = NO;  // one line per stretch of policy control, not one per notification
  if (!prefs || !prefs->HasPreference(kState) || !prefs->CanSetPreference(kState)) {
    if (!managedLogged) {
      managedLogged = YES;
      dew::Log("energy saver: %s is managed or unavailable; its effective value is left as it is", kState);
    }
    return;
  }
  managedLogged = NO;
  const BOOL lowPower = NSProcessInfo.processInfo.lowPowerModeEnabled;
  const int state = lowPower ? 3 : 0;
  CefRefPtr<CefValue> current = prefs->GetPreference(kState);
  if (current && current->GetType() == VTYPE_INT && current->GetInt() == state) {
    return;
  }
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetInt(state);
  CefString error;
  if (prefs->SetPreference(kState, value, error)) {
    dew::Log("energy saver %s, following Low Power Mode", lowPower ? "on" : "off");
  } else {
    dew::Log("energy saver: %s not set (%s)", kState, error.ToString().c_str());
  }
}

static CefRefPtr<CefRegistration> g_energySaverRegistration;

// Anything else changing the state (a managed policy coming or going) is answered with Dew's own again, on the next
// turn: setting a preference from inside its change notification aborts Chromium.
class EnergySaverObserver : public CefPreferenceObserver {
 public:
  void OnPreferenceChanged(const CefString&) override {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (g_energySaverRegistration) {  // cleared before CefShutdown
        ApplyEnergySaver();
      }
    });
  }

 private:
  IMPLEMENT_REFCOUNTING(EnergySaverObserver);
};

// MARK: Profile-wide settings (every profile: the shared one, isolated ones, incognito)

// nil / absent = never set (Chromium's own default is left alone).
static NSNumber* g_thirdPartyCookiesAllowed = nil;
static NSMutableDictionary<NSNumber*, NSNumber*>* g_defaultContentSettings = nil;  // cef_content_setting_types_t -> value
static BOOL g_globalContextReady = NO;
static cef_color_variant_t g_colorScheme = CEF_COLOR_VARIANT_SYSTEM;

// Chrome's own features that duplicate Dew's, and whose UI a person would have to answer, are off in every profile
// (prefs of Chromium 154). Dew's password manager is its own page script and native UI, not Chrome's, so it fills and
// saves as before. Chrome's: the "Save password?" and update bubbles, auto sign-in and its "Change your password" leak
// warning (which also sends credential hashes to Google); the address and card dropdowns and "Save card?"; the Translate
// bubble. `credentials_enable_service` only stops Chrome offering to
// save: logins Chrome saved before still fill and show in its dropdown (no pref turns that off). A value an extension
// controls (a password manager turning Chrome's saving off) or a policy sets can't be changed: it is left as it is, and
// Dew's value is written once it no longer is (the prefs are watched, `-watchChromiumUIOf:key:`).
static const char* const kChromiumUIOffPrefs[] = {
    "credentials_enable_service",            // Chrome offering to save: save / update bubbles, generation (not fill)
    "credentials_enable_autosignin",         // Chrome's auto sign-in ("Signing in as …")
    "profile.password_manager_leak_detection",  // "Change your password" after a sign-in Google finds in a breach
    "autofill.profile_enabled",              // addresses and the dropdown of earlier entries under text fields
    "autofill.credit_card_enabled",          // cards: the dropdown, "Save card?" and its other payment bubbles
    "translate.enabled",                     // "Translate this page?"
    // Safe Browsing: without a Google API key nothing comes back (list updates and download checks are refused), while
    // each download check still sent Google the file's address, referrer chain and name. On only in a run that names its
    // own flagged downloads (`g_keepSafeBrowsing`).
    "safebrowsing.enabled",
};

static NSArray<NSString*>* ChromiumUIOffPrefNames() {
  NSMutableArray* names = [NSMutableArray array];
  for (const char* name : kChromiumUIOffPrefs) {
    [names addObject:@(name)];
  }
  return names;
}

// Tests only (`-setChromiumPreferenceForTesting:…exempt:YES`): profiles where Chrome's own UI is left on, for the
// self-tests' positive controls (a save bubble, a Translate bubble). Empty in the app.
static std::vector<CefRefPtr<CefRequestContext>> g_chromiumUIExempt;

static BOOL ChromiumUIExempt(CefRefPtr<CefRequestContext> context) {
  for (const auto& c : g_chromiumUIExempt) {
    if (c->IsSame(context)) {
      return YES;
    }
  }
  return NO;
}

static void ApplyChromiumUIOff(CefRefPtr<CefRequestContext> context) {
  if (!context || ChromiumUIExempt(context)) {
    return;
  }
  auto set = [&](const char* name, bool wanted) {
    if (!context->HasPreference(name)) {
      dew::Log("chromium ui off: %s not registered in this Chromium", name);
      return;
    }
    CefRefPtr<CefValue> current = context->GetPreference(name);
    if (current && current->GetType() == VTYPE_BOOL && current->GetBool() == wanted) {
      return;
    }
    if (!context->CanSetPreference(name)) {
      dew::Log("chromium ui off: %s is managed (policy or extension); left as it is", name);
      return;
    }
    CefRefPtr<CefValue> value = CefValue::Create();
    value->SetBool(wanted);
    CefString error;
    if (!context->SetPreference(name, value, error)) {
      dew::Log("chromium ui off: %s not set (%s)", name, error.ToString().c_str());
    }
  };
  for (const char* name : kChromiumUIOffPrefs) {
    set(name, dew::g_keepSafeBrowsing && strcmp(name, "safebrowsing.enabled") == 0);
  }
}

// The extension that holds Chrome's password saving off in `context` (`chrome.privacy.services.passwordSavingEnabled`
// set to false: a password manager's "make it the default" setting, or one that does it at every start), or nil.
// Chromium keeps each extension's value in its entry of the profile's `extensions.settings` pref, under the scope it was
// set for ("preferences", or "regular_only_preferences"); the pref is then not settable. Of several enabled ones, the
// newest install wins, as in Chromium's ExtensionPrefValueMap. A private page's own profile is never asked.
static NSString* PasswordSavingController(CefRefPtr<CefRequestContext> context) {
  static const char* const kPref = "credentials_enable_service";
  static const char* const kSettings = "extensions.settings";
  if (!context || !context->HasPreference(kPref) || context->CanSetPreference(kPref) || !context->HasPreference(kSettings)) {
    return nil;
  }
  CefRefPtr<CefValue> value = context->GetPreference(kPref);
  if (!value || value->GetType() != VTYPE_BOOL || value->GetBool()) {
    return nil;
  }
  CefRefPtr<CefValue> settingsValue = context->GetPreference(kSettings);
  CefRefPtr<CefDictionaryValue> settings = settingsValue && settingsValue->GetType() == VTYPE_DICTIONARY
                                               ? settingsValue->GetDictionary()
                                               : nullptr;
  if (!settings) {
    return nil;
  }
  auto stamp = [](CefRefPtr<CefDictionaryValue> entry) -> long long {
    for (const char* key : {"last_update_time", "install_time"}) {
      if (entry->GetType(key) == VTYPE_STRING) {
        return atoll(entry->GetString(key).ToString().c_str());
      }
    }
    return 0;
  };
  auto disabled = [](CefRefPtr<CefDictionaryValue> entry) {
    switch (entry->GetType("disable_reasons")) {
      case VTYPE_LIST:
        return entry->GetList("disable_reasons")->GetSize() > 0;
      case VTYPE_INT:
        return entry->GetInt("disable_reasons") != 0;
      default:
        return entry->GetType("state") == VTYPE_INT && entry->GetInt("state") == 0;  // older Chromium: 0 = disabled
    }
  };
  NSString* winner = nil;
  long long winnerStamp = -1;
  CefDictionaryValue::KeyList ids;
  settings->GetKeys(ids);
  for (const auto& identifier : ids) {
    CefRefPtr<CefDictionaryValue> entry = settings->GetType(identifier) == VTYPE_DICTIONARY ? settings->GetDictionary(identifier) : nullptr;
    if (!entry || disabled(entry)) {
      continue;
    }
    bool holdsOff = false;
    for (const char* scope : {"preferences", "regular_only_preferences"}) {
      CefRefPtr<CefDictionaryValue> prefs = entry->GetType(scope) == VTYPE_DICTIONARY ? entry->GetDictionary(scope) : nullptr;
      if (prefs && prefs->GetType(kPref) == VTYPE_BOOL && !prefs->GetBool(kPref)) {
        holdsOff = true;
      }
    }
    const long long at = holdsOff ? stamp(entry) : -1;
    if (holdsOff && at >= winnerStamp) {
      winner = dew::ToNS(identifier.ToString());
      winnerStamp = at;
    }
  }
  return winner;
}

// A value of one of these prefs changing (an extension that controlled it uninstalled or disabled, a policy gone,
// anything writing it) is answered with Dew's own again, on the next turn: setting a preference from inside its change
// notification aborts Chromium. Without it, uninstalling a password manager that had turned Chrome's saving off through
// `chrome.privacy` brought Chrome's bubbles back until the next launch.
static BOOL g_chromiumUIReapplyPending = NO;

class ChromiumUIObserver : public CefPreferenceObserver {
 public:
  void OnPreferenceChanged(const CefString&) override {
    if (g_chromiumUIReapplyPending) {
      return;
    }
    g_chromiumUIReapplyPending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
      g_chromiumUIReapplyPending = NO;
      [[DewEngineCore current] applyChromiumUIOffToLoadedProfiles];
      [[DewEngineCore current] checkPasswordSavingControllers];
    });
  }

 private:
  IMPLEMENT_REFCOUNTING(ChromiumUIObserver);
};

// Extensions' key bindings (`extensions.commands`) changed in a watched profile: a key set at
// chrome://extensions/shortcuts, a suggested key Chrome assigned at install, keys removed with an uninstall. Counted on
// the spot (this runs on the main thread, as every CEF UI callback here), so the app's cached action keys are never
// served for a change already made (`extensionKeyBindingsRevision`).
static NSUInteger g_extensionKeyBindingsRevision = 0;

class ExtensionKeyBindingsObserver : public CefPreferenceObserver {
 public:
  void OnPreferenceChanged(const CefString&) override { ++g_extensionKeyBindingsRevision; }

 private:
  IMPLEMENT_REFCOUNTING(ExtensionKeyBindingsObserver);
};

// Every Chromium page fails like a page that doesn't exist, but the few Dew keeps (`DewBlockedPages.h`): the profile's
// URL blocklist and allow-list, plain preferences (no policy: chrome://management still says the browser isn't
// managed). Saved with the profile, so they're there before the next launch's first page; written again only when a
// list changes. The allow-list first: for the moment between the two, the old blocklist with the new allow-list.
static void ApplyURLList(CefRefPtr<CefRequestContext> context, const char* pref, NSArray<NSString*>* filters,
                         BOOL incognito) {
  if (!context->HasPreference(pref)) {
    dew::Log("blocked pages: %s not registered in this Chromium", pref);
    return;
  }
  CefRefPtr<CefListValue> list = CefListValue::Create();
  for (NSUInteger i = 0; i < filters.count; ++i) {
    list->SetString(i, filters[i].UTF8String);
  }
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetList(list);
  CefRefPtr<CefValue> current = context->GetPreference(pref);
  if (current && current->IsEqual(value)) {
    return;
  }
  if (!context->CanSetPreference(pref)) {
    dew::Log("blocked pages: %s is managed (policy); left as it is", pref);
    return;
  }
  CefString error;
  if (!context->SetPreference(pref, value, error)) {
    dew::Log("blocked pages: %s not set (%s)", pref, error.ToString().c_str());
    return;
  }
  dew::Log("blocked pages: %s, %lu filters set%s", pref, (unsigned long)filters.count, incognito ? " (incognito)" : "");
}

static void ApplyBlockedPages(CefRefPtr<CefRequestContext> context, BOOL incognito) {
  ApplyURLList(context, "policy.url_allowlist", DewEngineURLAllowlist(), incognito);
  ApplyURLList(context, "policy.url_blocklist", DewEngineURLBlocklist(), incognito);
}

static void ApplyProfileSettings(CefRefPtr<CefRequestContext> context, BOOL incognito) {
  if (!context) {
    return;
  }
  ApplyBlockedPages(context, incognito);
  ApplyChromiumUIOff(context);
  context->SetChromeColorScheme(g_colorScheme, 0);
  if (g_thirdPartyCookiesAllowed) {
    // Chrome's "Block third-party cookies" (CookieControlsMode: 0 = allow, 1 = block third-party).
    CefRefPtr<CefValue> value = CefValue::Create();
    value->SetInt(g_thirdPartyCookiesAllowed.boolValue ? 0 : 1);
    CefString error;
    if (!context->SetPreference("profile.cookie_controls_mode", value, error)) {
      dew::Log("third-party cookies: profile.cookie_controls_mode not set (%s)", error.ToString().c_str());
    }
  }
  if (!incognito) {
    // Defaults for every site (both URLs empty; CEF ignores that for incognito); per-site settings keep precedence.
    for (NSNumber* type in g_defaultContentSettings) {
      context->SetContentSetting(CefString(), CefString(), (cef_content_setting_types_t)type.intValue,
                                 (cef_content_setting_values_t)g_defaultContentSettings[type].intValue);
    }
  }
}

- (void)forEachLoadedProfile:(void (^)(CefRefPtr<CefRequestContext> context, BOOL incognito))block {
  CefRefPtr<CefRequestContext> globalCtx = g_globalContextReady ? CefRequestContext::GetGlobalContext() : nullptr;
  if (globalCtx) {
    block(globalCtx, NO);
  }
  if (_accountContext && [_initializedContextKeys containsObject:_accountContextKey] &&
      (!globalCtx || !_accountContext->IsSame(globalCtx))) {
    block(_accountContext, NO);
  }
  for (const auto& it : _contexts) {
    if ([_initializedContextKeys containsObject:DewProfileContextKey(DewProfileKindIsolated, dew::ToNS(it.first))]) {
      block(it.second, NO);
    }
  }
  for (const auto& it : _incognitoContexts) {
    if ([_initializedContextKeys containsObject:it.second.readyKey]) {
      block(it.second.context, YES);
    }
  }
}

- (void)applyProfileSettingsToLoadedProfiles {
  [self forEachLoadedProfile:^(CefRefPtr<CefRequestContext> context, BOOL incognito) {
    ApplyProfileSettings(context, incognito);
  }];
}

- (void)applyChromiumUIOffToLoadedProfiles {
  if (_shutDown) {
    return;
  }
  [self forEachLoadedProfile:^(CefRefPtr<CefRequestContext> context, BOOL) {
    ApplyChromiumUIOff(context);
  }];
}

- (NSSet<NSString*>*)passwordSavingControllers {
  return _passwordSavingControllers ?: [NSSet set];
}

/// The extensions holding Chrome's password saving off in the loaded profiles (`PasswordSavingController`), worked out
/// again when one of the watched prefs changes and when a profile's watch starts or ends; the delegate hears a change.
- (void)checkPasswordSavingControllers {
  if (_shutDown) {
    return;
  }
  NSMutableSet<NSString*>* ids = [NSMutableSet set];
  [self forEachLoadedProfile:^(CefRefPtr<CefRequestContext> context, BOOL incognito) {
    if (NSString* identifier = incognito ? nil : PasswordSavingController(context)) {
      [ids addObject:identifier];
    }
  }];
  if ([ids isEqualToSet:self.passwordSavingControllers]) {
    return;
  }
  _passwordSavingControllers = [ids copy];
  dew::Log("password saving held off by %lu extension(s)", (unsigned long)ids.count);
  id<DewEngineDelegate> delegate = self.delegate;
  if ([delegate respondsToSelector:@selector(engine:passwordSavingControllersDidChange:)]) {
    [delegate engine:self passwordSavingControllersDidChange:_passwordSavingControllers];
  }
}

- (void)schedulePasswordSavingCheck {
  if (_passwordSavingCheckPending) {
    return;
  }
  _passwordSavingCheckPending = YES;
  dispatch_async(dispatch_get_main_queue(), ^{
    self->_passwordSavingCheckPending = NO;
    [self checkPasswordSavingControllers];
  });
}

- (nullable NSString*)passwordSavingControllerForProfile:(DewProfileKind)kind profileID:(nullable NSString*)profileID {
  return kind == DewProfileKindIncognito ? nil
                                        : PasswordSavingController([self existingRequestContextForKind:kind profileID:profileID]);
}

/// Watches the Chromium UI prefs of a loaded profile (`key`: its readiness key, "global" for Chromium's global
/// profile); the registrations go with the profile (`-forgetChromiumUIWatch:`), before its context is let go.
- (void)watchChromiumUIOf:(CefRefPtr<CefRequestContext>)context key:(NSString*)key {
  if (!context || !key || _chromiumUIWatches[key]) {
    return;
  }
  if (!_chromiumUIWatches) {
    _chromiumUIWatches = [NSMutableDictionary dictionary];
  }
  DewPrefRegistrations* regs = [DewPrefRegistrations new];
  CefRefPtr<ChromiumUIObserver> observer = new ChromiumUIObserver();
  for (NSString* name in ChromiumUIOffPrefNames()) {
    if (CefRefPtr<CefRegistration> r = context->AddPreferenceObserver(name.UTF8String, observer)) {
      regs->registrations.push_back(r);
    }
  }
  // The profile's extension key bindings too (any watched profile: the account's, a separate-cookies workspace's, a
  // private page's), and once more for the change that loading this profile may have missed.
  if (CefRefPtr<CefRegistration> r = context->AddPreferenceObserver("extensions.commands", new ExtensionKeyBindingsObserver())) {
    regs->registrations.push_back(r);
  }
  ++g_extensionKeyBindingsRevision;
  _chromiumUIWatches[key] = regs;
  [self schedulePasswordSavingCheck];
}

- (NSUInteger)extensionKeyBindingsRevision {
  return g_extensionKeyBindingsRevision;
}

- (void)forgetChromiumUIWatch:(nullable NSString*)key {
  if (key) {
    [_chromiumUIWatches removeObjectForKey:key];
  } else {
    [_chromiumUIWatches removeAllObjects];
  }
  [self schedulePasswordSavingCheck];
}

- (void)forgetChromiumUIWatchesExceptGlobal {
  for (NSString* key in _chromiumUIWatches.allKeys) {
    if (![key isEqualToString:@"global"]) {
      [_chromiumUIWatches removeObjectForKey:key];
    }
  }
}

- (BOOL)fedcmEnabled {
  return dew::FedCmEnabled();
}

+ (BOOL)fedcmShowsInNarrowPages {
  return dew::FedCmNarrowPagesSupported();
}

+ (BOOL)chromeMadeTabsSurviveAccountSwitch {
  return dew::ChromeMadeBrowsersAfterGlobalReleaseSupported();
}

+ (BOOL)devToolsDockedKeysAndMenu {
  return dew::DevToolsDockedKeysSupported();
}

+ (BOOL)devToolsInOwnWindowSupported {
  return dew::DevToolsOwnWindowSupported();
}

+ (BOOL)autoplaySitePolicySupported {
  return dew::AutoplaySitePolicyExported();
}

- (void)setThirdPartyCookiesAllowed:(BOOL)allowed {
  g_thirdPartyCookiesAllowed = @(allowed);
  dew::Log("third-party cookies: %s", allowed ? "allowed" : "blocked");
  [self forEachLoadedProfile:^(CefRefPtr<CefRequestContext> context, BOOL) {
    if (!context) {
      return;
    }
    CefRefPtr<CefValue> value = CefValue::Create();
    value->SetInt(allowed ? 0 : 1);
    CefString error;
    if (!context->SetPreference("profile.cookie_controls_mode", value, error)) {
      dew::Log("third-party cookies: profile.cookie_controls_mode not set (%s)", error.ToString().c_str());
    }
  }];
}

- (void)setColorScheme:(DewColorScheme)scheme {
  switch (scheme) {
    case DewColorSchemeLight: g_colorScheme = CEF_COLOR_VARIANT_LIGHT; break;
    case DewColorSchemeDark: g_colorScheme = CEF_COLOR_VARIANT_DARK; break;
    default: g_colorScheme = CEF_COLOR_VARIANT_SYSTEM; break;
  }
  [self forEachLoadedProfile:^(CefRefPtr<CefRequestContext> context, BOOL) {
    if (context) {
      context->SetChromeColorScheme(g_colorScheme, 0);
    }
  }];
}

- (void)setDefaultContentSetting:(DewContentSetting)setting value:(DewContentSettingValue)value {
  if ((setting == DewContentSettingCamera || setting == DewContentSettingMicrophone) && value == DewContentSettingValueAllow) {
    // Chrome has no "allow" default for these (content_settings_info.cc; only DCHECKed, so a Release build stores it):
    // every site would get the camera / microphone without asking.
    value = DewContentSettingValueAsk;
  }
  if (!g_defaultContentSettings) {
    g_defaultContentSettings = [NSMutableDictionary dictionary];
  }
  const cef_content_setting_types_t cefType = DewCefContentSettingType(setting);
  const cef_content_setting_values_t cefValue = DewCefContentSettingValue(value);
  g_defaultContentSettings[@(cefType)] = @(cefValue);
  [self forEachLoadedProfile:^(CefRefPtr<CefRequestContext> context, BOOL incognito) {
    if (context && !incognito) {
      context->SetContentSetting(CefString(), CefString(), cefType, cefValue);
    }
  }];
}

- (void)globalContextDidInitialize {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self globalContextDidInitialize];
    });
    return;
  }
  g_globalContextReady = YES;
  CefRefPtr<CefRequestContext> globalCtx = CefRequestContext::GetGlobalContext();
  if (_accountProfile && _singleProfileBoot && !_globalProfileReleased && globalCtx) {
    if (!_accountContext) {
      _accountContext = globalCtx;
      _accountContextKey = [NSString stringWithFormat:@"account#%ld", (long)++_accountSerial];
      dew::LaunchMark("engine.accountContextMade");
      dew::Log("account profile opened (single-profile global): %s", _accountProfile.UTF8String);
    }
    if (!_initializedContextKeys) {
      _initializedContextKeys = [NSMutableSet set];
    }
    if (_accountContextKey) {
      [_initializedContextKeys addObject:_accountContextKey];
    }
    ApplyProfileSettings(globalCtx, NO);
    [self watchChromiumUIOf:globalCtx key:@"global"];
    dew::LaunchMark("engine.firstProfileInitialized");
    if (_accountContextKey) {
      NSArray* pending = _whenContextReady[_accountContextKey];
      [_whenContextReady removeObjectForKey:_accountContextKey];
      for (void (^block)(void) in pending) {
        block();
      }
    }
  } else {
    ApplyProfileSettings(globalCtx, NO);
    // Start loading the open account's profile as soon as Chromium's global context initializes inside CefInitialize(),
    // overlapping its ThreadPool disk IO with the remainder of CefInitialize() and AppDelegate setup.
    if (_accountProfile) {
      (void)[self accountContext];
    }
    [self watchChromiumUIOf:globalCtx key:@"global"];
  }
  ApplyEnergySaver();
  if (!g_energySaverRegistration) {
    if (CefRefPtr<CefPreferenceManager> prefs = CefPreferenceManager::GetGlobalPreferenceManager()) {
      g_energySaverRegistration = prefs->AddPreferenceObserver(kEnergySaverState, new EnergySaverObserver());
    }
  }
  if (!_powerStateObserver) {
    __weak DewEngineCore* weakSelf = self;
    _powerStateObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification*) {
                  DewEngineCore* s = weakSelf;
                  if (s && !s->_shutDown) {
                    ApplyEnergySaver();
                  }
                }];
  }
}

- (void)profileContextDidInitialize:(NSString*)key {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self profileContextDidInitialize:key];
    });
    return;
  }
  if (!_initializedContextKeys) {
    _initializedContextKeys = [NSMutableSet set];
  }
  if ([key hasPrefix:@"isolated:"]) {
    [_initializedContextKeys addObject:key];
    auto it = _contexts.find(dew::ToStd([key substringFromIndex:9]));
    if (it != _contexts.end()) {
      ApplyProfileSettings(it->second, NO);
      [self watchChromiumUIOf:it->second key:key];
    }
  } else if ([key hasPrefix:@"account#"]) {
    if (![key isEqualToString:_accountContextKey]) {
      return;  // an account let go before its profile finished loading
    }
    [_initializedContextKeys addObject:key];
    ApplyProfileSettings(_accountContext, NO);
    [self watchChromiumUIOf:_accountContext key:key];
  } else if ([key hasPrefix:@"incognito:"]) {
    BOOL live = NO;
    for (const auto& it : _incognitoContexts) {
      if ([it.second.readyKey isEqualToString:key]) {
        live = YES;
        ApplyProfileSettings(it.second.context, YES);
        [self watchChromiumUIOf:it.second.context key:key];
      }
    }
    if (!live) {
      return;  // released before it finished initializing (its page closed at once)
    }
    [_initializedContextKeys addObject:key];
  } else {
    [_initializedContextKeys addObject:key];
  }
  NSArray* pending = _whenContextReady[key];
  [_whenContextReady removeObjectForKey:key];
  if (pending.count) {
    dew::Log("profile %s ready: creating %lu waiting browser(s)", key.UTF8String, (unsigned long)pending.count);
  }
  for (void (^block)(void) in pending) {
    block();
  }
  if ([key hasPrefix:@"isolated:"]) {
    [self isolatedProfileDidInitialize:[key substringFromIndex:9]];
  }
}

- (void)isolatedProfileDidInitialize:(NSString*)profileID {
  if (!_initializedIsolatedProfiles) {
    _initializedIsolatedProfiles = [NSMutableSet set];
  }
  [_initializedIsolatedProfiles addObject:profileID];
  dew::Log("isolated profile %s initialized", profileID.UTF8String);
  id<DewEngineDelegate> delegate = self.delegate;
  if ([delegate respondsToSelector:@selector(engine:isolatedProfileDidLoad:)]) {
    [delegate engine:self isolatedProfileDidLoad:profileID];
  }
}

- (DewProfileKind)profileKindForRequestContext:(CefRefPtr<CefRequestContext>)context profileID:(NSString**)profileID {
  *profileID = nil;
  if (!context || context->IsGlobal()) {
    return DewProfileKindShared;
  }
  std::string path = context->GetCachePath().ToString();
  if (_accountContext && (context->IsSame(_accountContext) || (!path.empty() && path == _accountContext->GetCachePath().ToString()))) {
    return DewProfileKindShared;
  }
  for (const auto& it : _contexts) {
    if (context->IsSame(it.second) || (!path.empty() && path == it.second->GetCachePath().ToString())) {
      *profileID = dew::ToNS(it.first);
      return DewProfileKindIsolated;
    }
  }
  for (const auto& it : _incognitoContexts) {
    if (context->IsSame(it.second.context)) {
      *profileID = dew::ToNS(it.first);
      return DewProfileKindIncognito;
    }
  }
  if (dew::IsOffTheRecordCachePath(path)) {
    // Off the record but not one of ours (never expected: Chrome creates tabs in the context of the page / extension
    // that asked): track it so it is released with its browsers like the others.
    NSString* adopted = [NSString stringWithFormat:@"adopted-%ld", (long)++_incognitoSerial];
    NSString* readyKey = [NSString stringWithFormat:@"%@#%ld", DewProfileContextKey(DewProfileKindIncognito, adopted), (long)_incognitoSerial];
    _incognitoContexts[dew::ToStd(adopted)] = IncognitoContext{context, readyKey};
    if (!_initializedContextKeys) {
      _initializedContextKeys = [NSMutableSet set];
    }
    [_initializedContextKeys addObject:readyKey];
    ApplyProfileSettings(context, YES);
    [self watchChromiumUIOf:context key:readyKey];
    dew::Log("unknown off-the-record context adopted as incognito %s", adopted.UTF8String);
    *profileID = adopted;
    return DewProfileKindIncognito;
  }
  return DewProfileKindShared;
}

// `block` in the turn after the first Core Animation commit (its observer is 2000000) made while `view` is in a window:
// the frame that shows it is out before the block runs (SwiftUI can put a view in its window a pass after the change that
// asked for it). Queued from an observer after the commit, so what the block makes (a browser's ghost window) is committed
// in its own turn. At the latest 0.25 s after the ask, in a window or not (a page that never shows still loads).
static void DewRunAfterShownCommit(NSView* view, void (^block)(void)) {
  __weak NSView* weakView = view;
  const CFAbsoluteTime asked = CFAbsoluteTimeGetCurrent();
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 2000001, ^(CFRunLoopObserverRef o, CFRunLoopActivity) {
        if (weakView.window == nil && CFAbsoluteTimeGetCurrent() - asked < 0.25) {
          return;
        }
        void (^run)(void) = block;  // held here: invalidating the observer lets go of this handler and what it holds
        CFRunLoopObserverInvalidate(o);
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, run);
        CFRunLoopWakeUp(CFRunLoopGetMain());
      });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
  CFRunLoopWakeUp(CFRunLoopGetMain());  // asked from inside a before-waiting observer: still another turn
  // The fallback needs a pass to run in.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.26 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    CFRunLoopWakeUp(CFRunLoopGetMain());
  });
}

// MARK: Browsers

- (DewBrowser*)createBrowserWithURL:(NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit {
  return [self createBrowserWithURL:url
                        profileKind:kind
                          profileID:profileID
                             hidden:hidden
                        afterCommit:afterCommit
                     deferUntilLoad:NO];
}

- (DewBrowser*)createBrowserWithURL:(NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit
                    deferUntilLoad:(BOOL)deferUntilLoad {
  return [self createBrowserWithURL:url
                        profileKind:kind
                          profileID:profileID
                             hidden:hidden
                        afterCommit:afterCommit
                     deferUntilLoad:deferUntilLoad
                        initialSize:NSZeroSize];
}

- (DewBrowser*)createBrowserWithURL:(NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit
                    deferUntilLoad:(BOOL)deferUntilLoad
                       initialSize:(NSSize)initialSize {
  return [self createBrowserWithURL:url
                        profileKind:kind
                          profileID:profileID
                             hidden:hidden
                        afterCommit:afterCommit
                     deferUntilLoad:deferUntilLoad
                        initialSize:initialSize
                         emptySpare:NO];
}

- (DewBrowser*)createBrowserWithURL:(NSURL*)url
                       profileKind:(DewProfileKind)kind
                         profileID:(NSString*)profileID
                            hidden:(BOOL)hidden
                       afterCommit:(BOOL)afterCommit
                    deferUntilLoad:(BOOL)deferUntilLoad
                       initialSize:(NSSize)initialSize
                        emptySpare:(BOOL)emptySpare {
  // Quitting or switching: closed, never made, and no profile is looked up for it (a switch's would be the last
  // account's, made again).
  const BOOL refused = _quitting || _shutDown || _switching;
  if (kind == DewProfileKindIsolated && !refused) {
    [self setProfileFolder:profileID deleted:NO];  // a page in it again: the profile is used, its folder stays
  }
  DewBrowser* browser = [[DewBrowser alloc] initWithEngine:self
                                             profileKind:kind
                                               profileID:profileID
                                          requestContext:refused ? nullptr : [self requestContextForKind:kind profileID:profileID]
                                                  active:!hidden
                                                internal:NO];
  if (initialSize.width >= 50 && initialSize.height >= 50) {
    [browser setInitialSize:initialSize];
  }
  if (emptySpare) {
    [browser setEmptySpare:YES];
  }
  if (refused) {
    [browser close:YES];  // never created: finishes synchronously
    return browser;
  }
  [self registerBrowser:browser];
  __weak DewEngineCore* weakSelf = self;
  void (^create)(void) = ^{
    DewEngineCore* engine = weakSelf;
    if (!engine || browser.isClosed) {
      return;
    }
    [engine whenProfileReady:kind
                   profileID:profileID
                         run:^{
                           DewEngineCore* s = weakSelf;
                           if (!s || browser.isClosed || s->_quitting || s->_shutDown) {
                             return;
                           }
                           CefRefPtr<CefDictionaryValue> info = [s makeExtraInfo];
                           if (info) {
                             info->SetBool("shown", browser.isVisible);  // the renderer's print hold, from the first document
                             // Seed true for armed spares so the first preload renderer mutes notifications before any
                             // script runs (same creation-time extra_info pattern as `shown`); adoption clears it
                             // permanently via `setSpeculativePreload(false)` + `OnFrameAttached`.
                             info->SetBool("speculativePreload", browser.speculativePreload || emptySpare);
                             browser.scriptsVersionAtCreate = s->_scriptsVersion;
                             browser.drmWatchVersionAtCreate = s->_drmWatchVersion;
                           }
                           [browser createWithURL:url extraInfo:info];
                         }];
  };
  void (^kickoff)(void) = ^{
    if (afterCommit) {
      DewRunAfterShownCommit(browser.hostView, create);
    } else {
      create();
    }
  };
  if (deferUntilLoad && !url) {
    [browser setDeferredCreate:kickoff];
  } else {
    kickoff();
  }
  return browser;
}

- (void)registerBrowser:(DewBrowser*)browser {
  _browsers[@(browser.handleIdentifier)] = browser;
}

- (void)unregisterBrowser:(DewBrowser*)browser {
  [_browsers removeObjectForKey:@(browser.handleIdentifier)];
  [_closingAccountBrowsers removeObject:browser];
  [self browserUnregistered:browser];
  if (browser.profileKind == DewProfileKindIncognito) {
    [self releaseIncognitoContextIfUnused:browser.profileIdentifier];
  }
}

- (DewBrowser*)browserForCefIdentifier:(int)identifier {
  for (DewBrowser* b in _browsers.allValues) {
    if (b.cefIdentifier == identifier) {
      return b;
    }
  }
  for (DewBrowser* b in _closingAccountBrowsers) {  // so Chrome's callbacks while it closes them still find them
    if (b.cefIdentifier == identifier) {
      return b;
    }
  }
  return nil;
}

- (void)browserCreated:(DewBrowser*)browser {
}

- (NSArray<DewBrowser*>*)allBrowsers {
  return [_browsers.allValues sortedArrayUsingComparator:^NSComparisonResult(DewBrowser* a, DewBrowser* b) {
    return a.handleIdentifier < b.handleIdentifier ? NSOrderedAscending : NSOrderedDescending;
  }];
}

// The URL Chrome is loading in a browser it created (visible entry: set before the first commit).
static NSString* DewChromeBrowserURL(CefRefPtr<CefBrowser> b) {
  if (!b) {
    return @"";
  }
  if (CefRefPtr<CefNavigationEntry> e = b->GetHost()->GetVisibleNavigationEntry()) {
    if (e->IsValid() && !e->GetURL().empty()) {
      return dew::ToNS(e->GetURL());
    }
  }
  CefRefPtr<CefFrame> f = b->GetMainFrame();
  return f ? dew::ToNS(f->GetURL()) : @"";
}

// The engine's internal extension management page (DewExtensions): never a user tab, even if Chrome recreates it.
static BOOL DewIsInternalManagementURL(NSString* url) {
  return [url isEqualToString:@"chrome://extensions/"] || [url isEqualToString:@"chrome://extensions"];
}

- (void)contentsBoundsRequested:(NSSize)size forCefIdentifier:(int)identifier {
  if (DewBrowser* b = [self browserForCefIdentifier:identifier]) {
    [b contentsBoundsRequested:size];
    return;
  }
  if (!_pendingContentsSizes) {
    _pendingContentsSizes = [NSMutableDictionary dictionary];
  }
  _pendingContentsSizes[@(identifier)] = [NSValue valueWithSize:size];
}

- (void)noteFedCmPopupURL:(NSURL*)url opener:(DewBrowser*)opener {
  _fedcmPopupURL = url;
  _fedcmPopupOpener = opener;
  _fedcmPopupAtMs = dew::NowMs();
}

// FedCM's pop-up: adopted within 1 s of FedCM asking (Chromium makes the browser inside that same call, measured 16 ms
// later), in the asking page's profile (FedCM's pop-up always opens there; an extension's window from another profile
// in that second isn't it), and on the URL's origin once it has one (a Chromium-made browser usually has none yet when
// it's adopted). Consumed once.
- (DewBrowser*)takeFedCmPopupOpenerFor:(CefRefPtr<CefBrowser>)cefBrowser {
  NSURL* wanted = _fedcmPopupURL;
  DewBrowser* opener = _fedcmPopupOpener;
  if (!wanted || !opener || dew::NowMs() - _fedcmPopupAtMs > 1000) {
    return nil;
  }
  CefRefPtr<CefBrowser> asker = opener.cefBrowser;
  CefRefPtr<CefRequestContext> askerContext = asker ? asker->GetHost()->GetRequestContext() : nullptr;
  CefRefPtr<CefRequestContext> context = cefBrowser->GetHost()->GetRequestContext();
  if (!askerContext || !context || !askerContext->IsSame(context)) {
    return nil;
  }
  NSString* seen = DewChromeBrowserURL(cefBrowser);
  if (seen.length && ![seen isEqualToString:@"about:blank"]) {
    NSURL* url = [NSURL URLWithString:seen];
    const BOOL samePort = (url.port == nil && wanted.port == nil) || [url.port isEqual:wanted.port];
    if (!url || ![url.scheme isEqualToString:wanted.scheme] || ![url.host isEqualToString:wanted.host] || !samePort) {
      return nil;
    }
  }
  _fedcmPopupURL = nil;
  _fedcmPopupOpener = nil;
  return opener;
}

static NSInteger g_unparentedBrowsersAdopted = 0;

+ (NSInteger)unparentedBrowsersAdopted {
  return g_unparentedBrowsersAdopted;
}

- (void)adoptUnparentedBrowser:(CefRefPtr<CefBrowser>)cefBrowser {
  DewPumpNoteFastLoadBurst();
  g_unparentedBrowsersAdopted++;
  if (_shutDown || _quitting) {
    cefBrowser->GetHost()->CloseBrowser(true);
    return;
  }
  // A tab Chrome made in a profile let go by an account switch (an extension of that account still running): never
  // shown in another account's windows. Adopted, then closed, as below (closing it at once crashes Chromium).
  BOOL stale = _switching || [self isStaleRequestContext:cefBrowser->GetHost()->GetRequestContext()];
  if (DewIsInternalManagementURL(DewChromeBrowserURL(cefBrowser))) {
    dew::Log("Chrome created browser %d on the internal extensions page: closing it (never a user tab)",
            cefBrowser->GetIdentifier());
    cefBrowser->GetHost()->CloseBrowser(true);
    return;
  }
  // Chrome creates tabs in the profile of the extension / page that asked: label the handle with that profile
  // (a workspace with separate cookies has its own copies of the extensions).
  CefRefPtr<CefRequestContext> context = cefBrowser->GetHost()->GetRequestContext();
  NSString* profileID = nil;
  DewProfileKind kind = [self profileKindForRequestContext:context profileID:&profileID];
  // Extension sync into this isolated profile: welcome / onboarding tabs of the (re)installed extensions are closed
  // (after adoption, like Chrome's post-install tab: closing a Chrome-created browser right away crashes Chromium).
  BOOL syncQuiet = kind == DewProfileKindIsolated && [self isIsolatedProfileSyncQuiet:profileID];
  DewBrowser* browser = [[DewBrowser alloc] initWithEngine:self
                                             profileKind:kind
                                               profileID:profileID
                                          requestContext:context
                                                  active:YES
                                                internal:NO];
  [self registerBrowser:browser];
  browser.unparentedOpener = [self takeFedCmPopupOpenerFor:cefBrowser];
  [browser adoptForeignBrowser:cefBrowser];
  // A size Chromium asked for before adoption (FedCM's pop-up): after `adoptForeignBrowser:`, which makes it a foreign
  // browser (its window may already be known by then: the size then resizes its card at once).
  if (NSValue* asked = _pendingContentsSizes[@(cefBrowser->GetIdentifier())]) {
    [_pendingContentsSizes removeObjectForKey:@(cefBrowser->GetIdentifier())];
    [browser contentsBoundsRequested:asked.sizeValue];
  }
  dew::Log("adopted unparented browser %d -> handle %ld (profile %s%s%s)", cefBrowser->GetIdentifier(),
          (long)browser.handleIdentifier, kind == DewProfileKindIsolated ? "isolated " : (kind == DewProfileKindIncognito ? "incognito " : "shared"),
          profileID.UTF8String ?: "", "");
  if (stale) {
    dew::Log("closing Chrome-created browser %d: its profile isn't the open account's", cefBrowser->GetIdentifier());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      if (!browser.isClosed) {
        [browser close:YES];
      }
    });
    return;
  }
  // An import installing extensions: what they open on their own (welcome, help pages) is told the extension it came
  // from, below, when Chromium's tag doesn't say (patch 0060); the app closes, holds or shows it (`TabRuntime`).
  BOOL importQuiet = kind == DewProfileKindShared && [self hasQuietExtensionInstalls];
  if (syncQuiet || importQuiet || dew::NowMs() < _suppressPostInstallTabsUntilMs) {
    // After a Web Store install Chrome opens a New Tab page in a tabbed window just to anchor its "extension added"
    // bubble (our windows have no toolbar). Dew shows its own confirmation: drop that tab silently.
    __weak DewEngineCore* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      DewEngineCore* s = weakSelf;
      if (!s || browser.isClosed) {
        return;
      }
      // The address Chrome is loading, committed or not: a tab an extension opens on a website that takes longer than
      // this to answer has no committed address yet, and an empty one counts as Chrome's New Tab page below (a link the
      // person clicked in the extension's popup right after an install was closed as one).
      NSString* url = browser.url.absoluteString ?: @"";
      if (CefRefPtr<CefBrowser> cb = browser.cefBrowser) {
        NSString* loading = DewChromeBrowserURL(cb);
        if (loading.length) {
          url = loading;
        }
      }
      const std::string logged = dew::LogAddress(kind == DewProfileKindIncognito, dew::ToStd(url));
      if (syncQuiet) {
        dew::Log("closing Chrome-created tab (%s) in isolated profile %s during its extension sync", logged.c_str(),
                profileID.UTF8String);
        [browser close:YES];
        return;
      }
      void (^deliverOrDrop)(void) = ^{
        DewEngineCore* s2 = weakSelf;
        if (!s2 || browser.isClosed) {
          return;
        }
        // A New Tab page opens about:blank as soon as it starts (`openedForChromeNewTabPage`): dropped all the same.
        if (url.length == 0 || [url hasPrefix:@"chrome://new-tab-page"] || [url hasPrefix:@"chrome://newtab"] ||
            [url hasPrefix:@"chrome-search://"] || browser.openedForChromeNewTabPage) {
          dew::Log("closing Chrome's post-install tab (%s)", logged.c_str());
          [browser close:YES];
          return;
        }
        [s2 deliverUnparentedBrowser:browser];
      };
      if (importQuiet) {
        BOOL mayWait = NO;
        if (NSString* owner = [s quietInstallOwningTabURL:url mayWait:&mayWait]) {
          dew::Log("a tab Chrome opened (%s) as an import installs %s: the app decides", logged.c_str(), owner.UTF8String);
          browser.importInstallOwner = owner;
          deliverOrDrop();
          return;
        }
        if (mayWait) {
          // A website while an install waits on the store's answer: the extension's onInstalled can open it a moment
          // before that answer reaches here. Asked again once it may have.
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            DewEngineCore* s2 = weakSelf;
            if (!s2 || browser.isClosed) {
              return;
            }
            NSString* later = browser.url.absoluteString ?: url;
            if (CefRefPtr<CefBrowser> laterCB = browser.cefBrowser) {
              NSString* loading = DewChromeBrowserURL(laterCB);
              if (loading.length) {
                later = loading;
              }
            }
            if (NSString* owner = [s2 quietInstallOwningTabURL:later mayWait:nil]) {
              dew::Log("a tab Chrome opened (%s) as an import installs %s: the app decides",
                      dew::LogAddress(NO, dew::ToStd(later)).c_str(), owner.UTF8String);
              browser.importInstallOwner = owner;
            }
            deliverOrDrop();
          });
          return;
        }
      }
      deliverOrDrop();
    });
    return;
  }
  __weak DewEngineCore* weakSelf = self;
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
    DewEngineCore* s = weakSelf;
    if (!s || browser.isClosed) {
      return;
    }
    if (DewIsInternalManagementURL(DewChromeBrowserURL(browser.cefBrowser))) {
      dew::Log("Chrome-created browser %ld is the internal extensions page: closing it (never a user tab)",
              (long)browser.handleIdentifier);
      [browser close:YES];
      return;
    }
    [s deliverUnparentedBrowser:browser];
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

// The app decides where it shows by what it is (an extension's popup window or a tab), so it waits for Chrome's window:
// usually tens of milliseconds, the time Chrome takes to show it.
- (void)deliverUnparentedBrowser:(DewBrowser*)browser {
  [browser replaceChromeMadePage];
  __weak DewEngineCore* weakSelf = self;
  __weak DewBrowser* weakBrowser = browser;
  [browser whenForeignWindowKnown:^{
    DewEngineCore* s = weakSelf;
    DewBrowser* b = weakBrowser;
    if (!s || !b || b.isClosed) {
      return;
    }
    if (DewIsInternalManagementURL(DewChromeBrowserURL(b.cefBrowser))) {
      dew::Log("Chrome-created browser %ld is the internal extensions page: closing it (never a user tab)",
              (long)b.handleIdentifier);
      [b close:YES];
      return;
    }
    id<DewEngineDelegate> delegate = s.delegate;
    if (!delegate) {
      if (!s->_pendingUnparentedBrowsers) {
        s->_pendingUnparentedBrowsers = [NSMutableArray array];
      }
      if (![s->_pendingUnparentedBrowsers containsObject:b]) {
        [s->_pendingUnparentedBrowsers addObject:b];
      }
      return;
    }
    [delegate engine:s didCreateUnparentedBrowser:b
         disposition:b.foreignWindowIsPopup ? DewDispositionNewPopup : DewDispositionNewForegroundTab];
  }];
}

- (void)suppressPostInstallTabsFor:(NSTimeInterval)seconds {
  // Patch 0032 v2: Chrome makes no post-install tab, so a tab Chrome opens now is an extension's own (its welcome page).
  if (DewEngineShowsNothingAfterInstalls()) {
    return;
  }
  [self testSuppressPostInstallTabsFor:seconds];
}

- (void)testSuppressPostInstallTabsFor:(NSTimeInterval)seconds {
  _suppressPostInstallTabsUntilMs = dew::NowMs() + seconds * 1000;
}

// An import's extension installs (`installWebStoreExtension:…`): the tabs and windows Chrome opens for one on its own
// (its welcome or help page, from its onInstalled) reach the app told which extension they're from
// (`DewBrowser.importInstallOwner`), and it closes, holds or shows them (`TabRuntime`, `ExtensionPagesAfterTour`). Only
// tabs Chrome itself creates come here (`adoptUnparentedBrowser:`): never a page the person opens in Dew, nor a page's
// pop-up. Its own pages (chrome-extension://<id>/…) count from its queueing to 10 s after it's in; a website or blank
// page, which Chrome doesn't say the opener of without patch 0060, only from the store's answer that it's installing to
// 10 s after it's in, so a page the person opens through another extension during a long import (its prompt waiting,
// say) isn't taken for it.
static const double kQuietInstallAfterMs = 10000;
static const double kQuietInstallQueuedMs = 15 * 60 * 1000;  // a cap: the account closing clears it sooner

- (void)beginQuietTabsForExtensionInstall:(NSString*)identifier {
  if (!_quietInstallPagesUntilMs) {
    _quietInstallPagesUntilMs = [NSMutableDictionary dictionary];
    _quietInstallSitesUntilMs = [NSMutableDictionary dictionary];
  }
  _quietInstallPagesUntilMs[identifier] = @(dew::NowMs() + kQuietInstallQueuedMs);
  [_quietInstallSitesUntilMs removeObjectForKey:identifier];
}

- (void)storeAnsweredQuietInstall:(NSString*)identifier mayInstall:(BOOL)mayInstall {
  if (mayInstall && _quietInstallPagesUntilMs[identifier]) {
    _quietInstallSitesUntilMs[identifier] = @(dew::NowMs() + kQuietInstallAfterMs);
  }
}

- (void)endQuietTabsForExtensionInstall:(NSString*)identifier installed:(BOOL)installed {
  if (!_quietInstallPagesUntilMs[identifier]) {
    return;  // the account closed meanwhile
  }
  const double until = dew::NowMs() + kQuietInstallAfterMs;
  _quietInstallPagesUntilMs[identifier] = @(until);
  if (installed) {
    _quietInstallSitesUntilMs[identifier] = @(until);
  } else {
    [_quietInstallSitesUntilMs removeObjectForKey:identifier];
  }
}

- (BOOL)testHasQuietExtensionInstalls {
  return [self hasQuietExtensionInstalls];
}

- (void)forgetQuietInstallTabs {
  [_quietInstallPagesUntilMs removeAllObjects];
  [_quietInstallSitesUntilMs removeAllObjects];
}

static void PruneQuietInstalls(NSMutableDictionary<NSString*, NSNumber*>* until, double now) {
  // 2 s past the window: a tab's URL is read 400 ms after adoption (and again 1.5 s later while it waits).
  for (NSString* identifier in until.allKeys) {
    if (until[identifier].doubleValue + 2000 < now) {
      [until removeObjectForKey:identifier];
    }
  }
}

- (BOOL)hasQuietExtensionInstalls {
  const double now = dew::NowMs();
  PruneQuietInstalls(_quietInstallPagesUntilMs, now);
  PruneQuietInstalls(_quietInstallSitesUntilMs, now);
  return _quietInstallPagesUntilMs.count > 0;
}

// The installing extension a tab Chrome opened belongs to: its own page, or a website or blank page while an install's
// window for those is open (Chrome doesn't say which extension asked; with several, the one heard from last:
// `DewQuietInstallOwner.h`). Another extension's page is left alone. A
// website while an install still waits on the store's answer: `mayWait` (ask again shortly).
- (nullable NSString*)quietInstallOwningTabURL:(NSString*)url mayWait:(nullable BOOL*)mayWait {
  [self hasQuietExtensionInstalls];
  if (_quietInstallPagesUntilMs.count == 0) {
    return nil;
  }
  NSURL* parsed = [NSURL URLWithString:url];
  NSString* scheme = parsed.scheme.lowercaseString ?: @"";
  if ([scheme isEqualToString:@"chrome-extension"]) {
    return _quietInstallPagesUntilMs[parsed.host ?: @""] ? parsed.host : nil;
  }
  if (url.length == 0 || [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] ||
      [url isEqualToString:@"about:blank"]) {
    if (NSString* owner = dew::quietinstalls::SiteOwner(_quietInstallSitesUntilMs)) {
      return owner;
    }
    if (mayWait) {
      *mayWait = YES;
    }
  }
  return nil;
}

// MARK: Protected playback watch (WebKit routing)

- (int)drmWatchVersion {
  return _drmWatchVersion;
}

- (void)setProtectedPlaybackWatch:(BOOL)on {
  if (_protectedPlaybackWatch == on) {
    return;
  }
  _protectedPlaybackWatch = on;
  _protectedPlaybackWatchEverOn = _protectedPlaybackWatchEverOn || on;
  ++_drmWatchVersion;
  for (DewBrowser* b in _browsers.allValues) {
    CefRefPtr<CefBrowser> cb = b.cefBrowser;
    if (!cb) {
      continue;
    }
    std::vector<CefString> ids;
    cb->GetFrameIdentifiers(ids);
    for (const auto& fid : ids) {
      CefRefPtr<CefFrame> f = cb->GetFrameByIdentifier(fid);
      [self sendProtectedPlaybackWatchToFrame:f isToggle:YES];
    }
  }
}

// The flag of now to a frame's renderer (`Client::OnFrameAttached`): a renderer made after the toggle (another site's
// document) has only its page's creation-time extra_info otherwise. Nothing is sent while it was never on.
- (void)sendProtectedPlaybackWatchToFrame:(CefRefPtr<CefFrame>)frame {
  [self sendProtectedPlaybackWatchToFrame:frame isToggle:NO];
}

- (void)sendProtectedPlaybackWatchToFrame:(CefRefPtr<CefFrame>)frame isToggle:(BOOL)isToggle {
  if (!_protectedPlaybackWatchEverOn || !frame || !frame->IsValid()) {
    return;
  }
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create("dew.drmwatch");
  msg->GetArgumentList()->SetBool(0, _protectedPlaybackWatch);
  msg->GetArgumentList()->SetBool(1, isToggle);
  frame->SendProcessMessage(PID_RENDERER, msg);
}

// MARK: User scripts

static BOOL UserScriptsEqual(NSArray<DewUserScript*>* a, NSArray<DewUserScript*>* b) {
  if (a.count != b.count) {
    return NO;
  }
  for (NSUInteger i = 0; i < a.count; ++i) {
    DewUserScript* x = a[i];
    DewUserScript* y = b[i];
    if (x.atDocumentStart != y.atDocumentStart || x.allFrames != y.allFrames || x.matchAboutBlank != y.matchAboutBlank ||
        ![(x.name ?: @"") isEqualToString:(y.name ?: @"")] ||
        ![(x.source ?: @"") isEqualToString:(y.source ?: @"")] ||
        ![(x.preludeName ?: @"") isEqualToString:(y.preludeName ?: @"")] ||
        ![(x.preludeSource ?: @"") isEqualToString:(y.preludeSource ?: @"")] ||
        ![(x.matches ?: @[]) isEqualToArray:(y.matches ?: @[])]) {
      return NO;
    }
  }
  return YES;
}

- (int)scriptsVersion {
  return _scriptsVersion;
}

- (void)setUserScripts:(NSArray<DewUserScript*>*)scripts {
  if (_scriptsVersion > 0 && UserScriptsEqual(_userScripts, scripts)) {
    return;
  }
  _userScripts = [scripts copy];
  _scriptsVersion++;
  _userScriptListCache = nullptr;
  dew::Log("engine: user scripts v%d: %s", (int)_scriptsVersion,
          [[scripts valueForKey:@"name"] componentsJoinedByString:@","].UTF8String ?: "");
  if (_browsers.count == 0) {
    return;
  }
  CefRefPtr<CefListValue> list = [self userScriptList];
  for (DewBrowser* b in _browsers.allValues) {
    CefRefPtr<CefBrowser> cb = b.cefBrowser;
    if (!cb) {
      continue;
    }
    std::vector<CefString> ids;
    cb->GetFrameIdentifiers(ids);
    for (const auto& fid : ids) {
      CefRefPtr<CefFrame> f = cb->GetFrameByIdentifier(fid);
      if (!f) {
        continue;
      }
      CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_SCRIPTS_UPDATE);
      msg->GetArgumentList()->SetInt(0, _scriptsVersion);
      msg->GetArgumentList()->SetList(1, list->Copy());
      f->SendProcessMessage(PID_RENDERER, msg);
      [b noteScriptsSyncedToFrame:f version:_scriptsVersion];
    }
  }
}

// Chrome Web Store scripts (`dew-webstore`, `dew-webstore-labels`, `dew-webstore-callout`) are built directly into
// `Sources/Helper/helper_app.mm` so every browser creation avoids serializing ~7.5 KB of static JS over IPC.
// `kWebStoreLabelScript` stays exported here for `SelfTestSuites` via `+[DewEngineCore webStoreLabelScript]`.
static NSString* const kWebStoreLabelScript =
    @"(() => { const brand = /\\b(?:Google\\s)?Chrome\\b/; const english = /^(?:Add to|Remove from) Chrome$/;"
     "const text = el => (el.textContent || '').trim(); const nag = b => /^276336;/.test(b.getAttribute('jslog') || '');"
     "const shown = el => !el.closest('[aria-hidden=\"true\"]');"
     "const title = () => { for (const h of document.querySelectorAll('main h1')) if (shown(h)) return h; return null; };"
     "const named = scope => [...scope.querySelectorAll('button')].filter(b => !nag(b) && brand.test(text(b)));"
     "let item = null; let itemTitle = null;"
     "const find = () => { const h1 = title();"
     "  if (!item || !item.isConnected || h1 !== itemTitle) { item = null; itemTitle = h1;"
     "    const header = h1 && (h1.closest('main section') || (h1.parentElement && h1.parentElement.parentElement));"
     "    const near = header ? named(header) : []; if (near.length === 1) item = near[0]; }"
     "  return [...(item ? [item] : []), ...[...document.querySelectorAll('button')].filter(b => b !== item && english.test(text(b)) && shown(b))]; };"
     "const rename = b => { const w = document.createTreeWalker(b, NodeFilter.SHOW_TEXT);"
     "  for (let n; (n = w.nextNode());) { const t = n.nodeValue.replace(brand, 'Dew'); if (t !== n.nodeValue) n.nodeValue = t; } };"
     "const hide = el => { if (!el || el.style.display === 'none' || el.querySelector('h1') || !brand.test(el.textContent || '')) return;"
     "  if (el.querySelectorAll('button').length !== 1 || text(el).length > 300) return;"
     "  el.style.setProperty('display', 'none', 'important'); };"
     "const card = 'header > [role=dialog][aria-labelledby=promo-header]'; const callout = 'div:has(> iframe[name=callout])';"
     "const sheet = document.createElement('style');"
     "sheet.textContent = card + ':not([data-dew-keep]), ' + callout + ':not([data-dew-keep]) { display: none !important; }';"
     "const words = el => { let t = ''; const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);"
     "  for (let n; (n = w.nextNode());) if (!n.parentElement.closest('script, style, noscript, template')) t += n.nodeValue + ' ';"
     "  return t.replace(/Chrome Web Store/g, '').trim(); };"
     "const mark = (el, keep) => { if (keep !== el.hasAttribute('data-dew-keep')) el.toggleAttribute('data-dew-keep', keep); };"
     "const other = scope => { const t = words(scope); return !!t && !brand.test(t); };"
     "const frames = new WeakSet(); const docs = new WeakSet(); const said = new WeakMap();"
     "const inside = f => { try { const d = f.contentDocument; if (d && !docs.has(d)) { docs.add(d);"
     "    new MutationObserver(run).observe(d, { childList: true, subtree: true, characterData: true }); } return d && d.body; } catch (e) { return null; } };"
     "addEventListener('message', e => { if (e.origin !== 'https://ogs.google.com' || !e.data || typeof e.data.dewCallout !== 'boolean') return;"
     "  for (const f of document.querySelectorAll('div > iframe[name=callout]')) if (f.contentWindow === e.source) {"
     "    said.set(f, e.data.dewCallout); f.parentElement.setAttribute('data-dew-callout', e.data.dewCallout ? 'other' : 'chrome'); run(); } });"
     "const hideNags = () => { if (!sheet.isConnected && document.documentElement) document.documentElement.appendChild(sheet);"
     "  for (const c of document.querySelectorAll(card)) mark(c, !!c.querySelector('h1') || other(c));"
     "  for (const f of document.querySelectorAll('div > iframe[name=callout]')) {"
     "    if (!frames.has(f)) { frames.add(f); f.addEventListener('load', run); } const body = inside(f);"
     "    mark(f.parentElement, body ? other(body) : said.get(f) === true); }"
     "  for (const b of document.querySelectorAll('main button[jslog^=\"276336;\"]')) {"
     "    let box = b.closest('div:has(> div > div > button[jslog^=\"276336;\"])');"
     "    while (box && box.parentElement && box.parentElement.tagName === 'DIV' && box.parentElement.childElementCount === 1) box = box.parentElement;"
     "    hide(box); } };"
     "function run() { for (const b of find()) rename(b); hideNags(); }"
     "run(); new MutationObserver(run).observe(document, { childList: true, subtree: true, characterData: true,"
     "  attributes: true, attributeFilter: ['aria-hidden'] }); })();";

+ (NSString*)webStoreLabelScript {
  return kWebStoreLabelScript;
}

- (void)sendUserScriptsToFrame:(CefRefPtr<CefFrame>)frame {
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_SCRIPTS_UPDATE);
  msg->GetArgumentList()->SetInt(0, _scriptsVersion);
  msg->GetArgumentList()->SetList(1, [self userScriptList]);
  frame->SendProcessMessage(PID_RENDERER, msg);
}

- (CefRefPtr<CefListValue>)userScriptList {
  if (!_userScriptListCache || _userScriptListCacheVersion != _scriptsVersion) {
    _userScriptListCache = [self buildUserScriptList];
    _userScriptListCacheVersion = _scriptsVersion;
  }
  return _userScriptListCache->Copy();
}

- (CefRefPtr<CefListValue>)buildUserScriptList {
  CefRefPtr<CefListValue> list = CefListValue::Create();
  size_t i = 0;
  // A shared prelude's source goes once per list, with the first script naming it; the helper finds it by name.
  NSMutableDictionary<NSString*, NSString*>* preludesSent = [NSMutableDictionary dictionary];
  for (DewUserScript* s in _userScripts) {
    CefRefPtr<CefDictionaryValue> d = CefDictionaryValue::Create();
    d->SetString("name", dew::ToStd(s.name));
    d->SetString("source", dew::ToStd(s.source));
    d->SetBool("start", s.atDocumentStart);
    d->SetBool("allFrames", s.allFrames);
    d->SetBool("matchAboutBlank", s.matchAboutBlank);
    if (s.preludeName.length > 0 && s.preludeSource) {
      d->SetString("prelude", dew::ToStd(s.preludeName));
      NSString* sent = preludesSent[s.preludeName];
      if (!sent) {
        preludesSent[s.preludeName] = s.preludeSource;
        d->SetString("preludeSource", dew::ToStd(s.preludeSource));
      } else if (![sent isEqualToString:s.preludeSource]) {
        // The contract: scripts naming one prelude give the same source. The first one sent is the one frames run.
        dew::Log("user script %s names prelude %s with another source than an earlier script: the first is kept",
                s.name.UTF8String, s.preludeName.UTF8String);
      }
    }
    CefRefPtr<CefListValue> matches = CefListValue::Create();
    size_t j = 0;
    for (NSString* m in s.matches) {
      matches->SetString(j++, dew::ToStd(m));
    }
    d->SetList("matches", matches);
    list->SetDictionary(i++, d);
  }
  return list;
}

- (CefRefPtr<CefDictionaryValue>)makeExtraInfo {
  if (getenv("DEW_ENGINE_NO_EXTRA")) {
    return nullptr;
  }
  CefRefPtr<CefDictionaryValue> info = CefDictionaryValue::Create();
  info->SetInt("scriptsVersion", _scriptsVersion);
  info->SetList("scripts", [self userScriptList]);
  if (self.protectedPlaybackWatch) {
    info->SetBool("drmWatch", true);  // kMediaObserver's EME hooks (WebKit routing on)
  }
  return info;
}

// MARK: High refresh rate (patch 0027)

- (BOOL)mainFrameRateIsLive {
  return dew::g_mainFrameRateLive.load(std::memory_order_relaxed);
}

- (BOOL)setMainFrameFullRate:(BOOL)fullRate {
  if (!dew::g_mainFrameRateLive.load(std::memory_order_relaxed)) {
    return NO;
  }
  if (dew::g_mainFrameFullRate.exchange(fullRate, std::memory_order_relaxed) == (bool)fullRate) {
    return YES;
  }
  dew::g_mainFrameRateEverChanged.store(true, std::memory_order_relaxed);
  dew::Log("engine: high refresh rate: pages at %s", fullRate ? "the display's rate" : "60 Hz");
  // Every frame of every Dew page: a renderer that holds only a page's cross-site frame gets it too (repeats are
  // harmless). Browsers Dew doesn't list here (extension popups and side panels) get it with their next frame attach.
  for (DewBrowser* b in _browsers.allValues) {
    CefRefPtr<CefBrowser> cb = b.cefBrowser;
    if (!cb) {
      continue;
    }
    std::vector<CefString> ids;
    cb->GetFrameIdentifiers(ids);
    for (const auto& fid : ids) {
      [self sendMainFrameRateToFrame:cb->GetFrameByIdentifier(fid)];
    }
  }
  return YES;
}

- (void)sendMainFrameRateToFrame:(CefRefPtr<CefFrame>)frame {
  if (!dew::g_mainFrameRateLive.load(std::memory_order_relaxed) || !frame || !frame->IsValid()) {
    return;
  }
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_MAIN_FRAME_RATE);
  msg->GetArgumentList()->SetBool(0, dew::g_mainFrameFullRate.load(std::memory_order_relaxed));
  frame->SendProcessMessage(PID_RENDERER, msg);
}

- (void)sendMainFrameRateIfChangedToFrame:(CefRefPtr<CefFrame>)frame {
  if (!dew::g_mainFrameRateEverChanged.load(std::memory_order_relaxed)) {
    return;
  }
  [self sendMainFrameRateToFrame:frame];
}

// MARK: Cookies & data

- (void)setCookies:(NSArray<NSHTTPCookie*>*)cookies
           profile:(DewProfileKind)kind
         profileID:(NSString*)profileID
        completion:(void (^)(NSInteger))completion {
  NSMutableArray<DewCookie*>* list = [NSMutableArray arrayWithCapacity:cookies.count];
  for (NSHTTPCookie* c in cookies) {
    DewCookie* cookie = [[DewCookie alloc] init];
    cookie.name = c.name;
    cookie.value = c.value;
    cookie.domain = c.domain;
    cookie.path = c.path.length ? c.path : @"/";
    cookie.secure = c.isSecure;
    cookie.httpOnly = c.isHTTPOnly;
    cookie.expires = c.isSessionOnly ? nil : c.expiresDate;
    NSString* sameSite = c.sameSitePolicy.lowercaseString;
    cookie.sameSite = [sameSite isEqualToString:@"lax"]      ? DewCookieSameSiteLax
                      : [sameSite isEqualToString:@"strict"] ? DewCookieSameSiteStrict
                      : [sameSite isEqualToString:@"none"]   ? DewCookieSameSiteNone
                                                             : DewCookieSameSiteUnspecified;
    [list addObject:cookie];
  }
  [self importCookies:list profile:kind profileID:profileID completion:completion];
}


- (void)importCookies:(NSArray<DewCookie*>*)cookies
              profile:(DewProfileKind)kind
            profileID:(NSString*)profileID
           completion:(void (^)(NSInteger))completion {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager || !cookies.count) {
    completion(0);
    return;
  }
  class SetCallback : public CefSetCookieCallback {
   public:
    explicit SetCallback(std::function<void(bool)> fn) : fn_(std::move(fn)) {}
    void OnComplete(bool success) override {
      auto fn = fn_;
      dispatch_async(dispatch_get_main_queue(), ^{
        fn(success);
      });
    }

   private:
    std::function<void(bool)> fn_;
    IMPLEMENT_REFCOUNTING(SetCallback);
  };
  __block NSInteger remaining = (NSInteger)cookies.count;
  __block NSInteger ok = 0;
  void (^done)(BOOL) = ^(BOOL success) {
    if (success) {
      ok++;
    }
    if (--remaining == 0) {
      completion(ok);
    }
  };
  for (DewCookie* c in cookies) {
    CefCookie cc;
    // Host-only cookies (no Domain attribute: a domain without a leading dot) must be set with an empty domain against
    // the exact host, or Chromium turns them into domain cookies (and rejects `__Host-` ones).
    const BOOL domainCookie = [c.domain hasPrefix:@"."];
    NSString* host = domainCookie ? [c.domain substringFromIndex:1] : c.domain;
    NSString* path = c.path.length ? c.path : @"/";
    CefString(&cc.name) = dew::ToStd(c.name);
    CefString(&cc.value) = dew::ToStd(c.value);
    if (domainCookie) {
      CefString(&cc.domain) = dew::ToStd(c.domain);
    }
    CefString(&cc.path) = dew::ToStd(path);
    cc.secure = c.secure;
    cc.httponly = c.httpOnly;
    if (c.expires) {
      cc.has_expires = 1;
      cc.expires = DewCookieTime(c.expires);
    }
    // CEF 154's SetCookie ignores creation / last-access: Chromium stamps the import time. Passed anyway
    // (a creation time must accompany a last-access time in CreateSanitizedCookie) should a later CEF honor them.
    if (c.creation) {
      cc.creation = DewCookieTime(c.creation);
      if (c.lastAccess) {
        cc.last_access = DewCookieTime(c.lastAccess);
      }
    }
    switch (c.sameSite) {
      case DewCookieSameSiteLax:
        cc.same_site = CEF_COOKIE_SAME_SITE_LAX_MODE;
        break;
      case DewCookieSameSiteStrict:
        cc.same_site = CEF_COOKIE_SAME_SITE_STRICT_MODE;
        break;
      case DewCookieSameSiteNone:
        cc.same_site = CEF_COOKIE_SAME_SITE_NO_RESTRICTION;
        break;
      default:
        cc.same_site = CEF_COOKIE_SAME_SITE_UNSPECIFIED;
        break;
    }
    cc.priority = c.priority == DewCookiePriorityLow    ? CEF_COOKIE_PRIORITY_LOW
                  : c.priority == DewCookiePriorityHigh ? CEF_COOKIE_PRIORITY_HIGH
                                                       : CEF_COOKIE_PRIORITY_MEDIUM;
    // The URL decides the scheme/host checks and the source scheme: https for Secure cookies (and the __Secure-/__Host-
    // prefixes) unless the caller chose one.
    NSString* url = c.sourceURL.absoluteString
                        ?: [NSString stringWithFormat:@"%@://%@%@", c.secure ? @"https" : @"http", host, path];
    bool started = manager->SetCookie(dew::ToStd(url), cc, new SetCallback([done](bool s) { done(s); }));
    if (!started) {
      done(NO);
    }
  }
}

- (void)allCookiesForProfile:(DewProfileKind)kind
                   profileID:(NSString*)profileID
                  completion:(void (^)(NSArray<DewCookie*>*))completion {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  class Visitor : public CefCookieVisitor {
   public:
    explicit Visitor(void (^done)(NSArray<DewCookie*>*)) : done_(done), list_([NSMutableArray array]) {}
    ~Visitor() override {
      NSArray* result = [list_ copy];
      void (^done)(NSArray<DewCookie*>*) = done_;
      dispatch_async(dispatch_get_main_queue(), ^{
        done(result);
      });
    }
    bool Visit(const CefCookie& cookie, int count, int total, bool& deleteCookie) override {
      [list_ addObject:DewCookieFromCef(cookie)];
      return true;
    }

   private:
    void (^done_)(NSArray<DewCookie*>*);
    NSMutableArray* list_;
    IMPLEMENT_REFCOUNTING(Visitor);
  };
  // The visitor reports from its destructor, which also runs when VisitAllCookies refuses (it releases the visitor):
  // make sure the completion runs exactly once either way.
  __block BOOL called = NO;
  void (^once)(NSArray<DewCookie*>*) = ^(NSArray<DewCookie*>* result) {
    if (!called) {
      called = YES;
      completion(result);
    }
  };
  if (!manager || !manager->VisitAllCookies(new Visitor(once))) {
    once(@[]);
  }
}

- (void)flushCookiesForProfile:(DewProfileKind)kind profileID:(NSString*)profileID completion:(void (^)(void))completion {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  class Flushed : public CefCompletionCallback {
   public:
    explicit Flushed(void (^done)(void)) : done_(done) {}
    void OnComplete() override {
      void (^done)(void) = done_;
      dispatch_async(dispatch_get_main_queue(), ^{
        done();
      });
    }

   private:
    void (^done_)(void);
    IMPLEMENT_REFCOUNTING(Flushed);
  };
  __block BOOL called = NO;
  void (^once)(void) = ^{
    if (!called) {
      called = YES;
      completion();
    }
  };
  if (!manager || !manager->FlushStore(new Flushed(once))) {
    once();
  }
}

- (void)cookiesForURL:(NSURL*)url
              profile:(DewProfileKind)kind
            profileID:(NSString*)profileID
           completion:(void (^)(NSArray<NSHTTPCookie*>*))completion {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  class Visitor : public CefCookieVisitor {
   public:
    explicit Visitor(void (^done)(NSArray<NSHTTPCookie*>*)) : done_(done), list_([NSMutableArray array]) {}
    ~Visitor() override {
      NSArray* result = [list_ copy];
      void (^done)(NSArray<NSHTTPCookie*>*) = done_;
      dispatch_async(dispatch_get_main_queue(), ^{
        done(result);
      });
    }
    bool Visit(const CefCookie& cookie, int count, int total, bool& deleteCookie) override {
      NSMutableDictionary* props = [NSMutableDictionary dictionary];
      props[NSHTTPCookieName] = dew::ToNS(CefString(&cookie.name));
      props[NSHTTPCookieValue] = dew::ToNS(CefString(&cookie.value));
      props[NSHTTPCookieDomain] = dew::ToNS(CefString(&cookie.domain));
      props[NSHTTPCookiePath] = dew::ToNS(CefString(&cookie.path));
      if (cookie.secure) {
        props[NSHTTPCookieSecure] = @"TRUE";
      }
      if (cookie.httponly) {
        props[@"HttpOnly"] = @"TRUE";
      }
      switch (cookie.same_site) {
        case CEF_COOKIE_SAME_SITE_NO_RESTRICTION:
          props[NSHTTPCookieSameSitePolicy] = @"none";
          break;
        case CEF_COOKIE_SAME_SITE_LAX_MODE:
          props[NSHTTPCookieSameSitePolicy] = NSHTTPCookieSameSiteLax;
          break;
        case CEF_COOKIE_SAME_SITE_STRICT_MODE:
          props[NSHTTPCookieSameSitePolicy] = NSHTTPCookieSameSiteStrict;
          break;
        default:
          break;
      }
      if (cookie.has_expires) {
        props[NSHTTPCookieExpires] = [NSDate dateWithTimeIntervalSince1970:(double)cookie.expires.val / 1000000.0 - 11644473600.0];
      } else {
        props[NSHTTPCookieDiscard] = @"TRUE";
      }
      NSHTTPCookie* c = [NSHTTPCookie cookieWithProperties:props];
      if (c) {
        [list_ addObject:c];
      }
      return true;
    }

   private:
    void (^done_)(NSArray<NSHTTPCookie*>*);
    NSMutableArray* list_;
    IMPLEMENT_REFCOUNTING(Visitor);
  };
  __block BOOL called = NO;  // the visitor's destructor reports even when VisitUrlCookies refuses
  void (^once)(NSArray<NSHTTPCookie*>*) = ^(NSArray<NSHTTPCookie*>* result) {
    if (!called) {
      called = YES;
      completion(result);
    }
  };
  if (!manager || !manager->VisitUrlCookies(dew::ToStd(url.absoluteString), true, new Visitor(once))) {
    once(@[]);
  }
}

// MARK: Downloads

// Chromium numbers downloads per profile (workspaces with separate cookies and private pages each count from their own
// start): a download is known by its page's profile and its number. The app gets the engine's own number for it
// (DewDownload.identifier), unique across profiles. Dew's own pages name their profile (a private page's context has no
// cache path); a page Dew doesn't know, such as one Chrome made, names its request context's cache path. A download
// keeps its key: CEF reports it only through the page that started it, and not after that page closes (see
// -watchOrphanedDownloads).
- (NSString*)downloadKeyForBrowser:(CefRefPtr<CefBrowser>)browser item:(CefRefPtr<CefDownloadItem>)item {
  NSString* profile = @"";
  if (browser) {
    if (DewBrowser* b = [self browserForCefIdentifier:browser->GetIdentifier()]) {
      profile = [NSString stringWithFormat:@"%ld/%@", (long)b.profileKind, b.profileIdentifier ?: @""];
    } else if (CefRefPtr<CefRequestContext> context = browser->GetHost()->GetRequestContext()) {
      profile = dew::ToNS(context->GetCachePath()) ?: @"";
    }
  }
  return [NSString stringWithFormat:@"%@#%u", profile, item->GetId()];
}

- (BOOL)handleDownloadBefore:(CefRefPtr<CefBrowser>)browser
                        item:(CefRefPtr<CefDownloadItem>)item
                   suggested:(const CefString&)suggestedName
                    callback:(CefRefPtr<CefBeforeDownloadCallback>)callback {
  // Owning and releasing the uncontinued callback cancels a download that starts during shutdown.
  if (_quitting || _shutDown) { return YES; }
  // A Web Store install downloads the CRX through Chrome's WebstoreInstaller (update URL on clients2.google.com):
  // not a user download. Chrome's default handling keeps it in the profile's temp directory and installs it; taking
  // it over put the CRX into ~/Downloads and the app's download list (and could stall the install).
  NSURL* original = [NSURL URLWithString:dew::ToNS(item->GetOriginalUrl()) ?: @""];
  if ([original.host isEqualToString:@"clients2.google.com"] && [original.path hasPrefix:@"/service/update2/crx"]) {
    dew::Log("download %u: Web Store extension package, left to Chrome's installer", item->GetId());
    return NO;
  }
  id<DewEngineDelegate> delegate = self.delegate;
  // A page that never downloads (Magic Previews' hidden one, loading a ⌘-hovered link to a file): canceled before
  // "Ask me first" would ask for a folder, as the shutdown path cancels, by keeping the callback unexecuted.
  if (browser && [delegate respondsToSelector:@selector(engine:refusesDownloadFromBrowser:)] &&
      [delegate engine:self refusesDownloadFromBrowser:browser->GetIdentifier()]) {
    dew::Log("download %u: refused (its page never downloads)", item->GetId());
    return YES;
  }
  DewDownload* d = [[DewDownload alloc] initWithIdentifier:item->GetId()];
  d.browserIdentifier = browser ? browser->GetIdentifier() : 0;
  // Kept with the download through the folder choice: a private page's file is never named in the log.
  d.offTheRecord = !browser || dew::IsOffTheRecord([self browserForCefIdentifier:browser->GetIdentifier()], browser);
  NSString* name = dew::ToNS(suggestedName);
  if (!name.length) {
    name = @"download";
  }
  NSString* mime = dew::ToNS(item->GetMimeType());
  if ([delegate respondsToSelector:@selector(engine:chooseDestinationForSuggestedFilename:mimeType:completion:)]) {
    // "Ask me first": CEF waits while the callback is kept; dropping it unexecuted cancels the download.
    uint32_t itemID = item->GetId();
    NSString* key = [self downloadKeyForBrowser:browser item:item];
    [d updateFromItem:item];
    [d setSuggestedName:name];
    d.awaitingDestination = YES;
    _downloads[key] = d;
    CefRefPtr<CefBeforeDownloadCallback> pending = callback;
    __weak DewEngineCore* weakSelf = self;
    BOOL asks = [delegate engine:self
        chooseDestinationForSuggestedFilename:name
                                     mimeType:mime ?: @""
                                   completion:^(NSURL* directory) {
                                     DewEngineCore* strongSelf = weakSelf;
                                     [strongSelf continueDownload:itemID key:key name:name inDirectory:directory callback:pending];
                                   }];
    if (asks) {
      dew::Log("download %u: asking where to save", itemID);
      return YES;
    }
    d.awaitingDestination = NO;
    [_downloads removeObjectForKey:key];
  }
  NSURL* dest = [delegate engine:self destinationForSuggestedFilename:name mimeType:mime ?: @""];
  if (!dest) {
    NSURL* dir = [[NSFileManager defaultManager] URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    dest = [self uniqueDestinationIn:dir name:name];
  } else if (dest.hasDirectoryPath) {
    dest = [self uniqueDestinationIn:dest name:name];
  }
  d.destination = dest;
  [d updateFromItem:item];
  [d setSuggestedName:name];
  _downloads[[self downloadKeyForBrowser:browser item:item]] = d;
  [d refreshDanger];  // takes the download's GUID while its page is alive
  callback->Continue(dew::ToStd(dest.path), false);
  dew::Log("download %u -> %s", item->GetId(), dew::LogFile(d.offTheRecord, dew::ToStd(dest.path)).c_str());
  [self.delegate engine:self didStartDownload:d];
  [self watchOrphanedDownloads];
  return YES;
}

- (void)continueDownload:(uint32_t)itemID
                     key:(NSString*)key
                    name:(NSString*)name
             inDirectory:(NSURL*)directory
                callback:(CefRefPtr<CefBeforeDownloadCallback>)callback {
  DewDownload* d = _downloads[key];
  if (!d || !d.awaitingDestination) {
    return;
  }
  if (!directory) {
    // Not executing the callback cancels the download once it's released.
    [_downloads removeObjectForKey:key];
    dew::Log("download %u: canceled (no folder chosen)", itemID);
    return;
  }
  NSURL* dest = [self uniqueDestinationIn:directory name:name];
  d.destination = dest;
  d.awaitingDestination = NO;
  [d refreshDanger];  // takes the download's GUID while its page is alive
  callback->Continue(dew::ToStd(dest.path), false);
  dew::Log("download %u -> %s", itemID, dew::LogFile(d.offTheRecord, dew::ToStd(dest.path)).c_str());
  [self.delegate engine:self didStartDownload:d];
  [self watchOrphanedDownloads];
}

// CEF stops reporting a download once the page that started it closes (CefDownloadManagerDelegateImpl::
// OnBrowserDestroyed): its progress, Safe Browsing verdict and end are then read by GUID (patch 0007) every second,
// only while such a download is left. Armed when a download starts on no live page, and when a page with one closes.
- (void)downloadPageClosed:(int)cefIdentifier {
  BOOL had = NO;
  for (DewDownload* d in _downloads.allValues) {
    if (d.browserIdentifier == cefIdentifier) {
      d.pageClosed = YES;
      had = YES;
    }
  }
  if (had) {
    [self watchOrphanedDownloads];
  }
}

- (std::set<int>)liveDownloadPages {
  std::set<int> live;
  for (DewBrowser* b in _browsers.allValues) {
    live.insert(b.cefIdentifier);
  }
  return live;
}

static dew::DownloadPage DownloadPageOf(DewDownload* d) {
  dew::DownloadPage page;
  page.page = (int)d.browserIdentifier;
  page.awaiting_destination = d.awaitingDestination;
  page.page_closed = d.pageClosed;
  return page;
}

- (BOOL)anyDownloadOrphaned {
  std::vector<dew::DownloadPage> pages;
  for (DewDownload* d in _downloads.allValues) {
    pages.push_back(DownloadPageOf(d));
  }
  return dew::AnyDownloadOrphaned(pages, [self liveDownloadPages]);
}

- (void)watchOrphanedDownloads {
  if (_orphanedDownloadsTimer || !dew::DownloadDangerSupported() || ![self anyDownloadOrphaned]) {
    return;
  }
  __weak DewEngineCore* weakSelf = self;
  _orphanedDownloadsTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* timer) {
    [weakSelf pollOrphanedDownloads];
  }];
  [NSRunLoop.mainRunLoop addTimer:_orphanedDownloadsTimer forMode:NSRunLoopCommonModes];
}

- (void)pollOrphanedDownloads {
  if (_quitting || _shutDown || ![self anyDownloadOrphaned]) {
    [_orphanedDownloadsTimer invalidate];
    _orphanedDownloadsTimer = nil;
    return;
  }
  const std::set<int> livePages = [self liveDownloadPages];
  for (NSString* key in _downloads.allKeys) {
    DewDownload* d = _downloads[key];
    if (!dew::DownloadIsOrphaned(DownloadPageOf(d), livePages)) {
      continue;
    }
    const DewDownloadRefresh refresh = [d refreshFromChrome];
    if (refresh == DewDownloadRefreshUnchanged) {
      continue;
    }
    [self.delegate engine:self downloadDidUpdate:d];
    if (d.state == DewDownloadStateCompleted || d.state == DewDownloadStateCancelled || d.state == DewDownloadStateFailed) {
      dew::Log("download %s: ended after its page closed (state %ld%s)", key.UTF8String, (long)d.state,
              refresh == DewDownloadRefreshGone ? ", gone from Chrome" : "");
      d.itemCallback = nullptr;
      [_downloads removeObjectForKey:key];
    }
  }
}

- (NSURL*)uniqueDestinationIn:(NSURL*)dir name:(NSString*)name {
  // "name (1).ext" de-duplication (base split at first ".").
  NSString* base = name;
  NSString* ext = @"";
  NSRange dot = [name rangeOfString:@"."];
  if (dot.location != NSNotFound && dot.location > 0) {
    base = [name substringToIndex:dot.location];
    ext = [name substringFromIndex:dot.location];
  }
  if (base.length > 230) {
    base = [base substringToIndex:230];
  }
  NSFileManager* fm = [NSFileManager defaultManager];
  [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
  NSURL* candidate = [dir URLByAppendingPathComponent:[base stringByAppendingString:ext]];
  int n = 1;
  while ([fm fileExistsAtPath:candidate.path] || [fm fileExistsAtPath:[candidate.path stringByAppendingString:@".crdownload"]]) {
    candidate = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ (%d)%@", base, n++, ext]];
  }
  return candidate;
}

- (void)handleDownloadUpdated:(CefRefPtr<CefBrowser>)browser
                         item:(CefRefPtr<CefDownloadItem>)item
                     callback:(CefRefPtr<CefDownloadItemCallback>)callback {
  NSString* key = [self downloadKeyForBrowser:browser item:item];
  DewDownload* d = _downloads[key];
  if (!d) {
    // Web Store packages are Chrome's (see handleDownloadBefore): log their progress for diagnostics.
    NSURL* original = [NSURL URLWithString:dew::ToNS(item->GetOriginalUrl()) ?: @""];
    if ([original.host isEqualToString:@"clients2.google.com"] && [original.path hasPrefix:@"/service/update2/crx"]) {
      const auto key = std::make_pair(browser ? browser->GetIdentifier() : 0, item->GetId());
      if (item->IsInProgress()) {
        if (_quitting) { callback->Cancel(); }
        else { _webStoreDownloads[key] = callback; }
      } else {
        _webStoreDownloads.erase(key);
      }
      int pct = item->GetPercentComplete();
      if (item->IsComplete() || item->IsCanceled() || item->IsInterrupted() || pct == 0 || pct == 100) {
        dew::Log("download %u (Web Store package): %s %d%% %lld bytes%s", item->GetId(),
                item->IsComplete() ? "complete" : item->IsCanceled() ? "canceled" : item->IsInterrupted() ? "interrupted" : "in progress",
                pct, item->GetReceivedBytes(),
                item->IsInterrupted() ? [NSString stringWithFormat:@" reason=%d", (int)item->GetInterruptReason()].UTF8String : "");
      }
    }
    return;
  }
  d.itemCallback = callback;
  [d updateFromItem:item];
  [d refreshDanger];
  if (d.awaitingDestination) {
    return;  // reported once a folder is chosen
  }
  [self.delegate engine:self downloadDidUpdate:d];
  if (d.state == DewDownloadStateCompleted || d.state == DewDownloadStateCancelled || d.state == DewDownloadStateFailed) {
    d.itemCallback = nullptr;
    [_downloads removeObjectForKey:key];
  }
}

// MARK: Shutdown

static NSArray<NSWindow*>* DewChromiumWidgetWindows();

// Also while an account switch closes the last account's browsers: nothing new is made meanwhile (internal pages,
// Chrome-created tabs), as at quit.
- (BOOL)isQuitting {
  return _quitting || _switching;
}

- (BOOL)isShuttingDown {
  return _quitting || _shutDown;
}

// Quit ordering (a crash at quit): every Chrome `Browser` must be destroyed before CefShutdown destroys the profile —
// otherwise BrowserManagerService::Shutdown deletes the survivors and their window features (IPH controllers,
// tab-drag service, …) touch already-freed views (SIGSEGV in ~MemorySaverOptInIPHController / ~TabDragServiceImpl).
// A ghost's Browser lives until its CefWindow widget is destroyed, which happens after OnBeforeClose, so we wait
// for: no DewBrowser, no live CefBrowser of any kind, no ghost CefWindow — then keep pumping a little longer so the
// posted Browser deletions run. That last part (the settle wait) ends once what it waits for has run: two round trips
// through the IO thread (the tasks posted before the quiet began, then what those posted) and the UI thread's queue
// empty. 250 ms is its limit; DEW_QUIT_FIXED_WAITS=1 makes it a fixed 250 ms.
- (BOOL)shutdownStepQuiescent {
  const double now = dew::NowMs();
  if (!_quitting) {
    // If the message pump was still deferred (e.g. fatal DB open error before window show), start it now so async
    // shutdown settle round trips and browser/download teardown can drain immediately instead of hitting the 10 s cap.
    if (!_shutDown && !_pumpStarted) {
      _pumpStarted = YES;
      dew::PumpSetRunning(true);
    }
    _quitting = YES;
    dew::g_engineShuttingDown.store(true, std::memory_order_relaxed);
    _quitStartedMs = now;
    // Chrome's extension dialogs would close with their browsers: the prompts it asked Dew instead end now.
    DewEndAllChromeExtensionPrompts();
    _quiescentSinceMs = 0;
    if (!dew::QuitFixedWaits()) {
      dew::PumpWatchQuit();
    }
    _downloadCancellationDrained = _webStoreDownloads.empty();
    if (!_downloadCancellationDrained) {
      dew::Log("shutdown: canceling %zu pending Web Store downloads before closing browser tabs", _webStoreDownloads.size());
      for (const auto& entry : _webStoreDownloads) { entry.second->Cancel(); }
      _webStoreDownloads.clear();
      __weak DewEngineCore* weakSelf = self;
      CefPostTask(TID_UI, new dew::DownloadCancelBarrier(^{
        DewEngineCore* engine = weakSelf;
        if (engine) { engine->_downloadCancellationDrained = YES; }
      }));
    }
  }
  if (!_downloadCancellationDrained) { return NO; }
  if (!_quitBrowsersClosed) {
    _quitBrowsersClosed = YES;
    dew::Log("shutdown: closing %lu browsers (%zu live CEF browsers, %zu ghost windows)", (unsigned long)_browsers.count,
            dew::LiveBrowserCount(), dew::LiveGhostWindowCount());
    for (DewBrowser* b in _browsers.allValues) {
      [b close:YES];
    }
    dew::CloseAllLiveBrowsers();
    dew::QuitMark("engine.browsersCloseSent");
  }
  const BOOL browsersGone = _browsers.count == 0 && dew::LiveBrowserCount() == 0;
  if (browsersGone && dew::LiveGhostWindowCount() > 0 && !_forcedWindowClose && now - _quitStartedMs > 1500) {
    // Ghost windows normally close with their browser; close stragglers explicitly.
    _forcedWindowClose = YES;
    dew::Log("shutdown: closing %zu leftover ghost windows", dew::LiveGhostWindowCount());
    dew::CloseAllGhostWindows();
  }
  if (!browsersGone || dew::LiveGhostWindowCount() > 0) {
    _quiescentSinceMs = 0;
    return NO;
  }
  // Every other Chromium widget (Document PiP, DevTools, bubbles, adopted Chrome windows) owns a ui::Compositor
  // whose root frame sink must be gone before viz tears down (FATAL root_sink_map_.empty() otherwise).
  NSArray<NSWindow*>* widgets = DewChromiumWidgetWindows();
  if (widgets.count) {
    if (_widgetsSeenSinceMs == 0) {
      _widgetsSeenSinceMs = now;
    } else if (now - _widgetsSeenSinceMs > 500 && !_forcedWidgetClose) {
      _forcedWidgetClose = YES;
      dew::Log("shutdown: closing %lu leftover Chromium windows (%s)", (unsigned long)widgets.count,
              [[widgets valueForKey:@"className"] componentsJoinedByString:@","].UTF8String);
      for (NSWindow* w in widgets) {
        [w close];
      }
    }
    _quiescentSinceMs = 0;
    return NO;
  }
  if (_quiescentSinceMs == 0) {
    _quiescentSinceMs = now;
    dew::QuitMark("engine.quiescentStart");
    if (!dew::QuitFixedWaits()) {
      _settleRoundTrips = 0;
      [self postSettleRoundTrip:++_settleGeneration];
    }
  }
  const double waited = now - _quiescentSinceMs;
  if (dew::QuitFixedWaits()) {
    return waited >= dew::kQuitSettleMs;
  }
  if (_settleRoundTrips >= dew::kQuitSettleRoundTrips && dew::PumpQueueLooksEmpty()) {
    dew::Log("shutdown: settled %.0f ms after the last browser and window went", waited);
    dew::QuitMark("engine.settled");
    return YES;
  }
  if (waited >= dew::kQuitSettleMs) {
    dew::Log("shutdown: settle wait reached its %.0f ms limit (%d of %d IO round trips back, UI queue %s)", dew::kQuitSettleMs,
            _settleRoundTrips, dew::kQuitSettleRoundTrips, dew::PumpQueueLooksEmpty() ? "empty" : "busy");
    dew::QuitMark("engine.settleLimit");
    return YES;
  }
  return NO;
}

// The settle wait's round trips, one after the other: each counts only for the quiet stretch it was posted in.
- (void)postSettleRoundTrip:(NSUInteger)generation {
  __weak DewEngineCore* weakSelf = self;
  dew::PostIORoundTrip(^{
    DewEngineCore* engine = weakSelf;
    if (!engine || engine->_shutDown || generation != engine->_settleGeneration) {
      return;
    }
    if (++engine->_settleRoundTrips < dew::kQuitSettleRoundTrips) {
      [engine postSettleRoundTrip:generation];
    }
  });
}

// MARK: Switching accounts

// Another account's data in the same process. As at quit, every
// Chrome `Browser` goes first (each keeps its profile alive); then the contexts of the account's profiles are let go, and
// Chrome unloads those profiles once nothing else holds them. Nothing of the last account is reachable afterwards: its
// pages are closed, its contexts gone, and whatever Chrome still makes in its profiles is closed unseen
// (`adoptUnparentedBrowser:`).
- (void)switchToAccountProfile:(NSString*)name completion:(void (^)(void))completion {
  __weak DewEngineCore* weakSelf = self;
  [self closeAccountProfileWithCompletion:^{
    [weakSelf openAccountProfile:name];
    completion();
  }];
}

- (void)closeAccountProfileWithCompletion:(void (^)(void))completion {
  if (_shutDown || _quitting || !_accountProfile) {
    completion();
    return;
  }
  _switching = YES;
  _switchStartedMs = dew::NowMs();
  _switchQuiescentSinceMs = 0;
  _switchForcedWindowClose = NO;
  _widgetsSeenSinceMs = 0;
  dew::Log("switching profiles: closing %lu browsers (%zu live CEF browsers, %zu ghost windows)", (unsigned long)_browsers.count,
          dew::LiveBrowserCount(), dew::LiveGhostWindowCount());
  for (const auto& entry : _webStoreDownloads) {
    entry.second->Cancel();
  }
  _webStoreDownloads.clear();
  // Downloads are the profile's: they'd go on for an account no longer open.
  for (DewDownload* d in _downloads.allValues) {
    [d cancel];
  }
  [self forgetExtensionsOfProfiles];
  for (DewBrowser* b in _browsers.allValues) {
    [b close:YES];
  }
  dew::CloseAllLiveBrowsers();
  [self continueClosingAccountProfile:[completion copy]];
}

- (void)continueClosingAccountProfile:(void (^)(void))completion {
  if (_shutDown) {
    completion();
    return;
  }
  const double now = dew::NowMs();
  for (DewBrowser* b in _browsers.allValues) {
    if (!b.isClosed) {
      [b close:YES];  // made after the switch started (only by a path that doesn't check `isQuitting`)
    }
  }
  const BOOL browsersGone = _browsers.count == 0 && dew::LiveBrowserCount() == 0;
  if (browsersGone && dew::LiveGhostWindowCount() > 0 && !_switchForcedWindowClose && now - _switchStartedMs > 1500) {
    _switchForcedWindowClose = YES;
    dew::Log("switching profiles: closing %zu leftover ghost windows", dew::LiveGhostWindowCount());
    dew::CloseAllGhostWindows();
  }
  BOOL quiet = browsersGone && dew::LiveGhostWindowCount() == 0;
  if (quiet) {
    // DevTools, Document PiP, bubbles of the last account's pages.
    NSArray<NSWindow*>* widgets = DewChromiumWidgetWindows();
    if (widgets.count) {
      quiet = NO;
      if (_widgetsSeenSinceMs == 0) {
        _widgetsSeenSinceMs = now;
      } else if (now - _widgetsSeenSinceMs > 300) {
        _widgetsSeenSinceMs = now;
        for (NSWindow* w in widgets) {
          [w close];
        }
      }
    }
  }
  if (!quiet) {
    _switchQuiescentSinceMs = 0;
  } else if (_switchQuiescentSinceMs == 0) {
    _switchQuiescentSinceMs = now;
  }
  // Quiet for a moment (Chrome deletes a closed Browser on a later task), or 5 s at the most: what's still open then
  // can't reach the next account (its profile's contexts are let go, and Chrome's new tabs there are closed).
  const BOOL timedOut = now - _switchStartedMs > 5000;
  if ((quiet && now - _switchQuiescentSinceMs >= 100) || timedOut) {
    if (timedOut) {
      dew::Log("switching profiles: still %lu browsers / %zu live CEF browsers / %zu ghost windows after 5 s (%s): closed "
              "again and set apart, never the next account's",
              (unsigned long)_browsers.count, dew::LiveBrowserCount(), dew::LiveGhostWindowCount(), dew::LiveBrowserSummary().c_str());
      if (!_closingAccountBrowsers) {
        _closingAccountBrowsers = [NSMutableSet set];
      }
      for (DewBrowser* b in _browsers.allValues) {
        [b close:YES];
        [_closingAccountBrowsers addObject:b];
      }
      [_browsers removeAllObjects];
      dew::CloseAllLiveBrowsers();
      dew::CloseAllGhostWindows();
    }
    [self letGoOfAccountProfile];
    completion();
    return;
  }
  __weak DewEngineCore* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    DewEngineCore* s = weakSelf;
    if (s) {
      [s continueClosingAccountProfile:completion];
    } else {
      completion();
    }
  });
}

- (void)letGoOfAccountProfile {
  auto flush = [](CefRefPtr<CefRequestContext> context) {
    if (CefRefPtr<CefCookieManager> cookies = context ? context->GetCookieManager(nullptr) : nullptr) {
      cookies->FlushStore(nullptr);
    }
  };
  flush(_accountContext);
  for (const auto& it : _contexts) {
    flush(it.second);
  }
  const size_t let = _contexts.size() + _incognitoContexts.size() + (_accountContext ? 1 : 0);
  const BOOL wasGlobal = (_accountContext && _accountContext->IsGlobal());
  _accountContext = nullptr;
  _accountContextKey = nil;
  // Drop OTR and isolated child contexts before releasing the parent global account profile.
  _incognitoContexts.clear();
  _contexts.clear();
  if (wasGlobal) {
    [self forgetChromiumUIWatch:nil];
    g_globalContextReady = NO;
    g_chromiumUIExempt.clear();
    _globalProfileReleased = YES;
    const bool released = dew::ReleaseGlobalRequestContext();
    dew::Log("released global request context for account %s: %d", _accountProfile.UTF8String, released ? 1 : 0);
  } else {
    [self forgetChromiumUIWatchesExceptGlobal];
  }
  [_initializedContextKeys removeAllObjects];
  [_initializedIsolatedProfiles removeAllObjects];
  // Browsers asked for before the switch, waiting for their profile: closed above, never made.
  [_whenContextReady removeAllObjects];
  _deletedProfileFolders = nil;
  [self forgetMediaOrigins];
  dew::Log("closed account profile %s in %.0f ms: %zu contexts let go", _accountProfile.UTF8String, dew::NowMs() - _switchStartedMs, let);
  // No account's profiles are open until `openAccountProfile:`: nothing makes a context meanwhile (`noAccountOpen`).
  _accountProfile = nil;
}

- (void)openAccountProfile:(NSString*)name {
  if (_shutDown || !_switching) {
    return;
  }
  // Nothing of another account's may be the next one's: no context can be made while none is open, and any found
  // anyway goes (logged).
  const size_t stale = _contexts.size() + _incognitoContexts.size() + (_accountContext ? 1 : 0);
  if (stale) {
    dew::Log("opening account profile %s: dropped %zu contexts made while none was open", name.UTF8String, stale);
    _accountContext = nullptr;
    _accountContextKey = nil;
    [self forgetChromiumUIWatchesExceptGlobal];
    _contexts.clear();
    _incognitoContexts.clear();
    [_initializedContextKeys removeAllObjects];
  }
  _accountProfile = [name copy];
  // Its profiles aren't loaded (an account's profiles let go earlier in this run are kept by nothing but Chrome's
  // lazy unload, and nothing of theirs is open).
  dew::RemoveDeletedProfileFolders([self accountFilesPath], [self resolvedRoot], _accountProfile);
  if (![dew::ChromiumPatches() containsObject:@"0002-no-session-restore"]) {
    dew::DropChromiumSessions([self resolvedRoot], _accountProfile);
  }
  _switching = NO;
  [self accountContext];  // the next account's profile starts loading now
  dew::Log("opened account profile %s, %.0f ms after the switch started", name.UTF8String, dew::NowMs() - _switchStartedMs);
}

// Chromium Views windows still alive (any visibility): ghosts, Chrome-created browser windows, PiP, bubbles.
static NSArray<NSWindow*>* DewChromiumWidgetWindows() {
  Class cls = NSClassFromString(@"NativeWidgetMacNSWindow");
  NSMutableArray* out = [NSMutableArray array];
  for (NSWindow* w in NSApp.windows) {
    // A destroyed widget's NSWindow can linger (autoreleased) without content; only live ones count.
    if (cls && [w isKindOfClass:cls] && (w.isVisible || w.contentView.subviews.count > 0)) {
      [out addObject:w];
    }
  }
  return out;
}

// The network service's process: Chromium's utility process for network.mojom.NetworkService, a child of this one
// (0: none found).
static pid_t DewNetworkServiceProcess() {
  int count = proc_listchildpids(getpid(), nullptr, 0);
  if (count <= 0) {
    return 0;
  }
  std::vector<pid_t> pids((size_t)count + 16);
  count = proc_listchildpids(getpid(), pids.data(), (int)(pids.size() * sizeof(pid_t)));
  static const char kSubType[] = "--utility-sub-type=network.mojom.NetworkService";
  for (int i = 0; i < count && i < (int)pids.size(); i++) {
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, pids[i]};
    size_t size = 0;
    if (sysctl(mib, 3, nullptr, &size, nullptr, 0) != 0 || size == 0) {
      continue;
    }
    std::vector<char> args(size);
    if (sysctl(mib, 3, args.data(), &size, nullptr, 0) == 0 &&
        memmem(args.data(), size, kSubType, sizeof(kSubType) - 1) != nullptr) {
      return pids[i];
    }
  }
  return 0;
}

static BOOL DewProcessHasExited(pid_t pid) {
  struct proc_bsdinfo info;
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
    return YES;
  }
  return info.pbi_status == SZOMB;
}

/// Times the network service's exit against CefShutdown, which waits for it on the main thread: when it ends, on a
/// queue of its own (the main thread is busy in CefShutdown meanwhile). Logged next to CefShutdown's time.
class DewNetworkServiceExitWatch {
 public:
  DewNetworkServiceExitWatch() : pid_(DewNetworkServiceProcess()), exitedMs_(std::make_shared<std::atomic<double>>(0)) {
    if (!pid_) {
      return;
    }
    if (DewProcessHasExited(pid_)) {
      exitedBefore_ = YES;
      return;
    }
    source_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid_, DISPATCH_PROC_EXIT,
                                     dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    if (!source_) {
      return;
    }
    std::shared_ptr<std::atomic<double>> exited = exitedMs_;
    dispatch_source_set_event_handler(source_, ^{
      double expected = 0;
      exited->compare_exchange_strong(expected, dew::NowMs());
    });
    dispatch_resume(source_);
  }
  ~DewNetworkServiceExitWatch() {
    if (source_) {
      dispatch_source_cancel(source_);
    }
  }
  /// For the log line, `start` being when CefShutdown began.
  std::string Describe(double start) const {
    if (!pid_) {
      return "no network service process";
    }
    if (exitedBefore_) {
      return "the network service had exited before it";
    }
    const double exited = exitedMs_->load();
    if (exited > 0) {
      char buf[96];
      snprintf(buf, sizeof(buf), "the network service exited %.0f ms into it", exited - start);
      return buf;
    }
    return DewProcessHasExited(pid_) ? "the network service exited (time not seen)" : "the network service still running";
  }

 private:
  pid_t pid_;
  BOOL exitedBefore_ = NO;
  dispatch_source_t source_ = nullptr;
  std::shared_ptr<std::atomic<double>> exitedMs_;
};

- (void)shutdownFinish {
  if (_shutDown || !g_engine) {
    return;
  }
  _shutDown = YES;
  if (_powerStateObserver) {
    [NSNotificationCenter.defaultCenter removeObserver:_powerStateObserver];
    _powerStateObserver = nil;
  }
  g_energySaverRegistration = nullptr;
  [self forgetChromiumUIWatch:nil];
  g_chromiumUIExempt.clear();
  const double t0 = dew::NowMs();
  dew::QuitMark("engine.finishStart");
  const size_t liveBrowsers = dew::LiveBrowserCount();
  const size_t liveGhosts = dew::LiveGhostWindowCount();
  dew::BrowserPipe::Get()->Shutdown();
  if (dew::QuitFixedWaits()) {
    dew::PumpDrain(dew::kQuitDrainSeconds);
  } else {
    // What the pipe's failed callbacks and the last closes posted: done once a round trip through the IO thread posted
    // now is back, the UI thread's queue is empty and no Chromium window is left; at most kQuitDrainSeconds.
    __block BOOL roundTripBack = NO;
    dew::PostIORoundTrip(^{
      roundTripBack = YES;
    });
    const BOOL drained = dew::PumpDrainUntil(dew::kQuitDrainSeconds, ^bool {
      return roundTripBack && dew::PumpQueueLooksEmpty() && DewChromiumWidgetWindows().count == 0;
    });
    dew::QuitMark(drained ? "engine.drained" : "engine.drainLimit");
    if (!drained) {
      dew::Log("shutdown: drain before CefShutdown reached its %.0f ms limit (IO round trip %s, UI queue %s)",
              dew::kQuitDrainSeconds * 1000, roundTripBack ? "back" : "not back", dew::PumpQueueLooksEmpty() ? "empty" : "busy");
    }
  }
  const NSUInteger widgets = DewChromiumWidgetWindows().count;
  if (liveBrowsers || liveGhosts || _browsers.count || widgets) {
    // CefShutdown with live Chrome browsers crashes in profile teardown; exiting without it is the lesser evil
    // (cookies are flushed first; everything else is written by Chromium as it goes).
    dew::Log("shutdown: %zu CEF browsers / %zu ghost windows / %lu DewBrowsers / %lu Chromium windows still alive after "
            "%.0f ms (%s) — flushing cookies, skipping CefShutdown",
            liveBrowsers, liveGhosts, (unsigned long)_browsers.count, (unsigned long)widgets, t0 - _quitStartedMs,
            dew::LiveBrowserSummary().c_str());
    if (!_globalProfileReleased) {
      if (CefRefPtr<CefCookieManager> cookies = CefCookieManager::GetGlobalManager(nullptr)) {
        cookies->FlushStore(nullptr);
      }
    }
    if (_accountContext) {
      if (CefRefPtr<CefCookieManager> cookies = _accountContext->GetCookieManager(nullptr)) {
        cookies->FlushStore(nullptr);
      }
    }
    dew::PumpDrain(0.2);
    dew::PumpSetRunning(false);
    dew::QuitMark("engine.cefShutdownSkipped");
    return;
  }
  dew::PumpSetRunning(false);
  _userScriptListCache = nullptr;
  _contexts.clear();
  _incognitoContexts.clear();
  _accountContext = nullptr;
  [_browsers removeAllObjects];
  // Windows closing from here on (Chromium's own, in CefShutdown or just before) queue no occlusion update that would
  // run after CefShutdown, on the content client it frees (DewBrowser.mm).
  id occlusionChecker = dew::QuietOcclusionCheckerForShutdown();
  DewNetworkServiceExitWatch networkService;
  const double shutdownStart = dew::NowMs();
  dew::QuitMark("engine.cefShutdownStart");
  CefShutdown();
  dew::QuitMark("engine.cefShutdownEnd");
  dew::Log("shutdown complete: %.0f ms closing, %.0f ms CefShutdown (%s)", t0 - _quitStartedMs, dew::NowMs() - t0,
          networkService.Describe(shutdownStart).c_str());
  if (getenv("DEW_ENGINE_TEST_OCCLUSION_AFTER_SHUTDOWN")) {
    dew::ScheduleOcclusionUpdateForQuitTest(occlusionChecker);
  }
}

/// Synchronous shutdown (applicationWillTerminate safety net): pumps Chromium directly until quiescent (≤ 6 s).
- (void)shutdown {
  if (_shutDown || !g_engine) {
    return;
  }
  const double deadline = dew::NowMs() + 6000;
  while (![self shutdownStepQuiescent] && dew::NowMs() < deadline) {
    dew::PumpDrain(0.01);
  }
  [self shutdownFinish];
}

// MARK: Diagnostics

static NSInteger DewOpenFileDescriptors() {
  int bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nullptr, 0);
  if (bytes <= 0) {
    return -1;
  }
  std::vector<struct proc_fdinfo> fds((size_t)bytes / sizeof(struct proc_fdinfo) + 64);
  bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds.data(), (int)(fds.size() * sizeof(struct proc_fdinfo)));
  return bytes > 0 ? bytes / (int)sizeof(struct proc_fdinfo) : -1;
}

static NSInteger DewFileDescriptorLimit() {
  struct rlimit rl;
  return getrlimit(RLIMIT_NOFILE, &rl) == 0 ? (NSInteger)rl.rlim_cur : -1;
}

- (NSDictionary<NSString*, id>*)chromiumUIPreferencesForProfile:(DewProfileKind)kind profileID:(NSString*)profileID {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  NSString* key = nil;
  if (kind == DewProfileKindIncognito) {
    auto it = _incognitoContexts.find(dew::ToStd(profileID ?: @"default"));
    key = it != _incognitoContexts.end() ? it->second.readyKey : nil;
  }
  if (!context || (kind == DewProfileKindIncognito && ![_initializedContextKeys containsObject:key])) {
    return @{};
  }
  NSMutableDictionary* out = [NSMutableDictionary dictionary];
  for (NSString* name in ChromiumUIOffPrefNames()) {
    CefRefPtr<CefValue> v = context->HasPreference(name.UTF8String) ? context->GetPreference(name.UTF8String) : nullptr;
    out[name] = v && v->GetType() == VTYPE_BOOL ? @(v->GetBool()) : (id)NSNull.null;
  }
  return out;
}

- (BOOL)setChromiumPreferenceForTesting:(NSString*)name
                                  value:(BOOL)value
                                profile:(DewProfileKind)kind
                              profileID:(NSString*)profileID
                                 exempt:(BOOL)exempt {
  CefRefPtr<CefRequestContext> context = [self existingRequestContextForKind:kind profileID:profileID];
  if (!context) {
    return NO;
  }
  if (exempt && !ChromiumUIExempt(context)) {
    g_chromiumUIExempt.push_back(context);
  } else if (!exempt) {
    g_chromiumUIExempt.erase(std::remove_if(g_chromiumUIExempt.begin(), g_chromiumUIExempt.end(),
                                            [&](const CefRefPtr<CefRequestContext>& c) { return c->IsSame(context); }),
                             g_chromiumUIExempt.end());
  }
  CefRefPtr<CefValue> v = CefValue::Create();
  v->SetBool(value);
  CefString error;
  const bool ok = context->SetPreference(name.UTF8String, v, error);
  dew::Log("test: %s = %d in %s (exempt %d): %s", name.UTF8String, value, DewProfileContextKey(kind, profileID).UTF8String,
          exempt, ok ? "set" : error.ToString().c_str());
  return ok;
}

+ (NSString*)cefOwnDisabledFeatures {
  return dew::ToNS(dew::g_cef_own_disabled_features);
}

+ (NSString*)chromiumSwitchValue:(NSString*)name {
  CefRefPtr<CefCommandLine> cl = CefCommandLine::GetGlobalCommandLine();
  if (!cl || !cl->HasSwitch(name.UTF8String)) {
    return nil;
  }
  return dew::ToNS(cl->GetSwitchValue(name.UTF8String).ToString());
}

- (NSDictionary<NSString*, id>*)debugInfo {
  NSInteger ghosts = DewGhostWindowCount();
  return @{
    @"browsers" : @(_browsers.count),
    @"chromiumPatches" : dew::ChromiumPatches(),
    @"canDiscardPages" : @(self.canDiscardPages),
    @"canKeepPopupsInPage" : @(self.canKeepPopupsInPage),
    @"canReadPageContent" : @(self.canReadPageContent),
    @"ghostWindows" : @(ghosts),
    @"appWindows" : @(NSApp.windows.count),
    @"pumpWorkCount" : @(dew::PumpWorkCount()),
    @"pumpScheduleCount" : @(dew::PumpScheduleCount()),
    @"browserPipe" : @(dew::BrowserPipe::Get()->IsReady()),
    @"liveCefBrowsers" : @(dew::LiveBrowserCount()),
    @"openFds" : @(DewOpenFileDescriptors()),
    @"fdLimit" : @(DewFileDescriptorLimit()),
    @"liveGhostCefWindows" : @(dew::LiveGhostWindowCount()),
    @"chromeToolbar" : @(_settings.chromeToolbar),
    @"sandboxed" : @(_settings.sandboxed),
    @"incognitoContexts" : @(_incognitoContexts.size()),
    @"incognitoContextsCreated" : @(_incognitoCreated),
    @"incognitoContextsReleased" : @(_incognitoReleased),
    @"offTheRecordOfProfile" : @(dew::OffTheRecordOfProfileSupported()),
    @"extensionActions" : @(dew::ExtensionClickPatch().run != nullptr),
    @"siteQuestions" : @(dew::SiteQuestionsSupported()),
    // Patch 0026: the engine has the native form signal, and whether this run turned it off (measurement kill switch,
    // read by the renderers, which get the app's environment).
    @"nativeFormSignal" : @(dew::NativeFormSignalExported()),
    @"nativeFormSignalOff" : @(getenv("DEW_ENGINE_NO_NATIVE_FORM_SIGNAL") != nullptr),
    // 0026 v2 / 0040 v3 / 0051 v4: narrow/coalesced Blink mode, and the filter this run's renderers are asked for.
    @"nativeFormSignalV2" : @(dew::NativeFormSignalV2Exported()),
    @"nativeFormSignalV3" : @(dew::NativeFormSignalV3Exported()),
    @"nativeFormSignalV4" : @(dew::NativeFormSignalV4Exported()),
    @"formSignal" : @(dew::NativeFormSignalFilter()),
    @"nativePrintHold" : @(dew::NativePrintHoldExported()),
    @"nativeSubframeBootstrap" : @(dew::NativeSubframeBootstrapExported()),
    @"nativeFormReset" : @(dew::NativeFormResetExported()),
    @"passkeyDialog" : @(dew::PasskeyDialogSupported()),
    @"systemPasskeyCheckGate" : @(dew::SystemPasskeyCheckGateExported()),
    @"passkeyStore" : @(dew::PasskeyStoreSupported()),
    @"hiddenGpuEvict" : @(dew::HiddenGpuEvictExported()),
    @"parkHiddenCompositor" : @(dew::ParkHiddenCompositorExported()),
    @"blockHiddenAutoplay" : @(dew::BlockHiddenAutoplayExported()),
    @"autoplaySitePolicy" : @(dew::AutoplaySitePolicyExported()),
    @"devToolsDock" : @(dew::DevToolsDockEnabled()),
    @"screenSharePicker" : @(dew::DisplayCaptureSupported()),
    @"pumpMicrosecondSchedule" : @(dew::PumpScheduleUsExported()),
    @"nativeMediaHook" : @(dew::NativeMediaHookExported()),
    @"singleProfileBoot" : @(_singleProfileBoot),
    @"nativePasskeyGate" : @(dew::NativePasskeyGateExported()),
  };
}

+ (BOOL)nativePasskeyGateActive {
  // The renderer helper's own test (`NativePasskeyGateActive`): the export, Chromium's passkey dialog on, no JS gate forced.
  return dew::NativePasskeyGateExported() && getenv("DEW_ENGINE_PASSKEY_DIALOG") != nullptr && getenv("DEW_PASSKEY_JS_GATE") == nullptr;
}

- (NSDictionary<NSString*, id>*)pumpStatus {
  return dew::PumpStatus();
}

- (NSDictionary<NSString*, id>*)pumpStats {
  return dew::PumpStats();
}

+ (NSDictionary<NSString*, id>*)launchStats {
  return dew::LaunchEngineStats();
}

- (NSDictionary<NSString*, id>*)pumpFreezes {
  return dew::PumpWatchStats();
}

- (NSDictionary<NSString*, id>*)mainFreezes {
  return dew::MainFreezeStats();
}

+ (void)setMainFreezeHandler:(void (^)(NSDictionary<NSString*, id>*))handler {
  dew::MainFreezeSetHandler(handler);
}

+ (void)resetMainFreezeBudgetForTesting {
  dew::MainFreezeResetBudgetForTesting();
}

@end
