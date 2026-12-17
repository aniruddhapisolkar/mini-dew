// DewBrowser: one Chrome-style CEF browser hosted in a Dew NSView ("ghost-window reparenting").
//
// Chromium only supports Chrome-style browsers (full extension semantics) inside Views windows on macOS.
// Each DewBrowser therefore owns a frameless CefWindow ("ghost") hosting a CefBrowserView. Right after
// creation the two NSViews that make up the page -- ViewsCompositorSuperview (the CALayer tree the ghost's
// ui::Compositor draws into) and WebContentsViewCocoa (input, focus, accessibility, visibility) -- are moved
// into `hostView`, which the app embeds anywhere in its own windows.
//
// The ghost is kept alive but invisible: alpha 0, ignores mouse events, can never become key/main,
// excluded from window cycling and Mission Control. While the browser is shown it is a child window of the
// host view's window (so moves, Spaces and minimization follow automatically) and its frame tracks the host
// view's screen rect (so Chromium's own bubbles, select popups and window.screenX are positioned correctly).
// While hidden it is ordered out, which suspends its compositor.
#import "DewInternal.h"
#import <ImageIO/ImageIO.h>
#include <algorithm>
#include <cmath>
#import "DewClient.h"
#import "DewPersonInput.h"
#import "DewPumpActivity.h"
#import "DewScrollInput.h"
#include "DewExtensionPromptMatch.h"
#include "DewGhostFrame.h"
#include "DewTopSampleBackoff.h"
#include <dlfcn.h>
#include <libproc.h>
#include <malloc/malloc.h>
#include <signal.h>
#include <sys/resource.h>
#include <time.h>

#import <objc/message.h>
#import <objc/runtime.h>

#include "include/cef_command_ids.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_helpers.h"

#include <mutex>
#include <unordered_set>

using namespace dew;

// A width change must have settled this long before the page top is captured (window drags, split-screen and sidebar
// animations), and a settled change is measured once more. With patch 0037 (~3 ms native copy) + 40 ms settled grace,
// 0.65 s matches BASE's ~665 ms total quiet margin so post-resize toolbar samples stay cleanly outside live-resize settle.
static constexpr double kTopSampleWidthSettle = 0.65;
// A finished capture is used only once the document has reported no scroll away from its top for this long after it:
// the compositor can scroll the surface a little before the page's scroll event reaches the engine.
static constexpr double kTopSampleScrollGrace = 0.12;
// Shorter grace when the page is settled (not loading, no recent scroll input): still lets a programmatic scroll event
// from the renderer arrive before publishing, while cutting 80 ms from top-bar band updates.
static constexpr double kTopSampleSettledScrollGrace = 0.04;
// Native scroll input (wheel, trackpad gesture, momentum) must have been quiet this long: a fling into the page's top
// rubber-bands for a moment after the page already reports offset 0, showing its background above it.
static constexpr double kTopSampleInputSettle = 0.5;
// A gesture or momentum whose end never arrived stops counting as active after this long.
static constexpr double kTopSampleInputStale = 1.5;
// An accepted measurement is reused (no capture on getting back to the top, showing the page again) for this long when
// the page's top has nothing that can change its pixels without changing its styles; then it is verified once.
// `DEW_ENGINE_TOP_SAMPLE_REUSE_FOR` (seconds): tests set it, read each time (a test sets it while it runs); unset in use.
static double TopSampleReuseForSeconds() {
  const char* v = getenv("DEW_ENGINE_TOP_SAMPLE_REUSE_FOR");
  const double s = v ? atof(v) : 0;
  return s > 0 ? s : 60;
}
// A top that can (images, video, canvas, animations): verified this often while the page is shown at its top.
static constexpr double kTopSampleDynamicRefresh = 5;
// Measurement only: DEW_ENGINE_NO_TOP_SAMPLE=1 takes no top-color captures.
static const bool kNoTopSample = getenv("DEW_ENGINE_NO_TOP_SAMPLE") != nullptr;
// Kill switch (patch 0037): DEW_ENGINE_NO_NATIVE_TOP_COPY=1 forces full-viewport CDP Page.captureScreenshot instead
// of Viz's 4-DIP CopyFromSurface top-strip copy.
static const bool kNoNativeTopCopy = getenv("DEW_ENGINE_NO_NATIVE_TOP_COPY") != nullptr;
// Measurement only: DEW_ENGINE_NO_PAGE_PICTURE=1 skips rebuilding the crash card's thumbnail.
static const bool kNoPagePicture = getenv("DEW_ENGINE_NO_PAGE_PICTURE") != nullptr;
// Measurement only: DEW_ENGINE_KEY_SEARCH_ON_HIDE=1 hides a focused page with the focus still in
// it, as before, so AppKit picks the next key view itself (the old arm).
static const bool kKeySearchOnHide = getenv("DEW_ENGINE_KEY_SEARCH_ON_HIDE") != nullptr;
// Kill switch: DEW_PAGE_RESIZE_IN_LAYOUT=1 resizes a page's container (and the web contents and the page view's resize
// under it) inside the layout that changed the page's frame, as before, instead of after that pass's commit
// (`-[DewHostView resizeSubviewsWithOldSize:]`).
static const bool kPageResizeInLayout = getenv("DEW_PAGE_RESIZE_IN_LAYOUT") != nullptr;
// Live divider resize (sidebar and Side Page dividers): exact Chromium geometry synchronized to rendered frames
// (`DEW_MSG_RESIZE_ACK`), with a 60 Hz target and adaptive breathing room when a heavy page renders slowly.
static constexpr double kDividerResizeMinInterval = 0.016;
static constexpr double kDividerResizeAckTimeout = 0.12;
static constexpr double kDividerResizeMaxCooldown = 0.045;
static constexpr double kDividerResizeSlowThreshold = 0.025;
static NSInteger g_activeDividerResizes = 0;

static NSTimeInterval DewUptime() {
  return NSProcessInfo.processInfo.systemUptime;
}

// Renderers Dew ended for a stuck page ("Not responding" below).
static void DewNoteRendererEndedOnPurpose(int pid);
static BOOL DewRendererEndedOnPurpose(int pid);
static BOOL DewRendererEndedRecently(NSTimeInterval seconds);

// MARK: - Ghost NSWindow runtime subclass

static const void* kGhostOwnerKey = &kGhostOwnerKey;
static const void* kGhostAllowKey = &kGhostAllowKey;
static const void* kGhostFullscreenKey = &kGhostFullscreenKey;
static const void* kGhostKeyAllowedKey = &kGhostKeyAllowedKey;
static NSInteger g_unintendedGhostKeyCount = 0;

@interface DewWeakBox : NSObject
@property(nonatomic, weak) id value;
@end
@implementation DewWeakBox
@end

static DewBrowser* GhostOwner(NSWindow* w) {
  DewWeakBox* box = objc_getAssociatedObject(w, kGhostOwnerKey);
  return box.value;
}

static BOOL GhostOrderingAllowed(NSWindow* w) {
  return [objc_getAssociatedObject(w, kGhostAllowKey) boolValue];
}

static void SetGhostOrderingAllowed(NSWindow* w, BOOL allowed) {
  objc_setAssociatedObject(w, kGhostAllowKey, @(allowed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Owner-conditional method hooks installed once per class. Per-instance isa-swizzling is not possible:
// Chromium's CefNSWindow instances are already KVO-swizzled (NSKVONotifying_CefNSWindow). Each hook only
// changes behavior for objects that carry a DewBrowser owner; everything else calls the original IMP.
static NSMutableSet<NSString*>* HookedKeys() {
  static NSMutableSet* s = [NSMutableSet set];
  return s;
}

// Replacement IMPs installed by Hook(): a subclass that inherits one is already covered (hooks are installed on the
// Chromium widget base class early, and again on each ghost's own class).
static NSMutableSet<NSValue*>* HookIMPs() {
  static NSMutableSet* s = [NSMutableSet set];
  return s;
}

// `factory` receives the original IMP and returns the replacement block.
static void Hook(Class cls, SEL sel, id (^factory)(IMP original)) {
  NSString* key = [NSString stringWithFormat:@"%@.%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
  if ([HookedKeys() containsObject:key]) {
    return;
  }
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) {
    return;
  }
  [HookedKeys() addObject:key];
  IMP original = method_getImplementation(m);
  if ([HookIMPs() containsObject:[NSValue valueWithPointer:(const void*)original]]) {
    return;
  }
  IMP replacement = imp_implementationWithBlock(factory(original));
  [HookIMPs() addObject:[NSValue valueWithPointer:(const void*)replacement]];
  if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
    method_setImplementation(class_getInstanceMethod(cls, sel), replacement);
  }
}

static const void* kGhostMarkerKey = &kGhostMarkerKey;

// Set once per ghost and never cleared (outlives the owning DewBrowser while Chromium tears the window down).
static BOOL IsGhost(NSWindow* w) {
  return [objc_getAssociatedObject(w, kGhostMarkerKey) boolValue];
}

// Chromium windows shown without activating the app while Dew was in the background. They open behind the app
// in front; when Dew comes forward they come forward with it (clicking one Dew window brings only that one), so a page
// waiting on its dialog isn't left waiting on one the user can't see.
static const void* kShownBehindKey = &kShownBehindKey;

static NSHashTable<NSWindow*>* ShownBehind() {
  static NSHashTable* t = [NSHashTable weakObjectsHashTable];
  return t;
}

static void RememberShownBehind(NSWindow* w) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification*) {
                                                  for (NSWindow* b in ShownBehind().allObjects) {
                                                    if (b.isVisible && !IsGhost(b)) {
                                                      [b orderFront:nil];
                                                    }
                                                  }
                                                  [ShownBehind() removeAllObjects];
                                                }];
  });
  [ShownBehind() addObject:w];
}

// A Dew window has the keyboard while the app isn't active: only a non-activating panel can (Picture-in-Picture, ⌥⌘N's
// bar), and only because the user is working in it.
static BOOL UserWorksInDewPanel(void) {
  NSWindow* key = NSApp.keyWindow;
  return key && key.isVisible && !IsGhost(key) &&
         ![objc_getAssociatedObject(key, kShownBehindKey) boolValue];
}

static BOOL GhostKeyAllowed(NSWindow* w) {
  return [objc_getAssociatedObject(w, kGhostKeyAllowedKey) boolValue];
}

// Browsers Chrome created itself (extension chrome.tabs.create / windows.create) live in a Chrome UI window that
// Chrome shows on its own: it activates the app, makes the window key, and restores its alpha to 1 when the first
// frame arrives. Their DewBrowser registers here at OnAfterCreated — before Chrome shows the window — and the window
// hooks below turn the window into a ghost the moment Chrome first tries to activate or show it, so it is never on
// screen, key or clickable (measured before: key after ~50 ms, then visible at alpha 1 over the host window).
@interface DewBrowser (ForeignAdoption)
- (BOOL)claimForeignWindow:(NSWindow*)w;
- (BOOL)hasForeignWindow;
- (void)foreignWindowSetFrame:(NSRect)frame;
- (NSRect)webContentsRectInScreen;
- (void)countChromeUIWindow:(NSString*)verdict;
@end

// Kill switch for the Chrome-UI hiding of adopted windows (insets measured before the web contents leave the window,
// then kept up with Chromium's layout; bubbles anchored in the hidden UI): the old one-shot measurement, as before.
static BOOL ChromeUITrackingDisabled() {
  static const BOOL disabled = getenv("DEW_ENGINE_NO_CHROME_UI_TRACKING") != nullptr;
  return disabled;
}

// Our own browsers disable Chrome's status bubble (and zoom bubble) through CefBrowserSettings, but Chrome-created ones
// get default settings (no CEF API to change them), so hovering a link would show Chrome's status bubble — a separate,
// non-interactive child widget window of the adopted Chrome window — over Dew. Such overlays of adopted Chrome windows
// are kept transparent; the app gets the hovered URL through didHoverLink as for its own tabs. Interactive child
// windows (autofill, pickers, dialogs) are left alone.
static const void* kSuppressedOverlayKey = &kSuppressedOverlayKey;
// Decided once: a child window of an adopted Chrome window that reaches into its hidden UI but is kept as it is.
static const void* kKeptChromeUIWindowKey = &kKeptChromeUIWindowKey;
// Current child-window ordering of a ghost relative to its host (NSWindowBelow at rest; NSWindowAbove while a kept
// child widget window is attached) and re-entrancy guard for in-place reordering.
static const void* kGhostAppliedOrderKey = &kGhostAppliedOrderKey;
static const void* kGhostOrderSyncingKey = &kGhostOrderSyncingKey;

static BOOL IsSuppressedOverlay(NSWindow* w) {
  return [objc_getAssociatedObject(w, kSuppressedOverlayKey) boolValue];
}

// An adopted Chrome window's tab strip, toolbar and location bar sit above the host view, out of sight (the ghost is
// extended by the web contents' insets). A child widget window reaching into that band was placed from there:
//  - a dialog centered over the web contents: tab- and browser-modal dialogs (print preview, Chrome's confirmations;
//    its passkey dialogs too, which Dew doesn't let show) are placed at the middle of the contents with their
//    top 3 px above the toolbar's bottom (kConstrainedWindowOverlap). Kept: the page needs its answer.
//  - a bubble anchored at the location bar's left icon (TOP_LEFT arrow: device choosers, FedCM, site info). Kept as
//    before: a page's request waits on it (Dew's own choosers aren't there yet).
//  - anything else is anchored further right in the toolbar: the app menu and extension buttons ("<extension> is
//    disabled — accept the new permissions", seen in 0.0.41), the profile button, the omnibox's own icons (zoom,
//    passwords, translate, install). It would point at nothing over Dew: kept transparent, click-through, never key.
typedef NS_ENUM(NSInteger, DewChromeUIPlacement) { DewChromeUIOutside, DewChromeUIKept, DewChromeUIHidden };

static DewChromeUIPlacement ChromeUIPlacement(NSWindow* child, NSWindow* parent) {
  if (ChromeUITrackingDisabled()) {
    return DewChromeUIOutside;
  }
  // Chrome's top-chrome overlay of an (emulated) full-screen window: its tab strip and toolbar, revealed on hover.
  if ([NSStringFromClass(child.class) isEqualToString:@"NativeWidgetMacOverlayNSWindow"]) {
    return DewChromeUIHidden;
  }
  const NSRect web = [GhostOwner(parent) webContentsRectInScreen];
  const NSRect f = child.frame;
  if (NSIsEmptyRect(web)) {
    // No Chrome UI above the web contents (Chromium patch 0019 gives Chrome's own windows none; or nothing measured
    // yet): no band. A window centered over the page is the page's: a tab-modal dialog, which fades in click-through (and
    // may first show short: Chrome's security key dialog did at 56 pt, then 300), or Chrome's "Press Esc to exit full
    // screen" bubble, which Dew's own pages show too. Kept, so the non-interactive overlay rule doesn't take them.
    const NSRect content = [parent contentRectForFrameRect:parent.frame];
    return fabs(NSMidX(f) - NSMidX(content)) <= 2 ? DewChromeUIKept : DewChromeUIOutside;
  }
  if (NSMaxY(f) <= NSMaxY(web) + 1) {
    return DewChromeUIOutside;
  }
  if (fabs(NSMidX(f) - NSMidX(web)) <= 2) {
    return DewChromeUIKept;
  }
  const NSRect band = [parent contentRectForFrameRect:parent.frame];
  if (NSMinX(f) < NSMinX(band) + 200 && NSMidX(f) < NSMidX(web)) {
    return DewChromeUIKept;
  }
  return DewChromeUIHidden;
}

// The window to give the keyboard back to when a hidden bubble had taken it: the frontmost real window.
static void HandKeyBack(NSWindow* from) {
  for (NSWindow* o in NSApp.orderedWindows) {
    if (o != from && o.isVisible && !IsGhost(o) && !IsSuppressedOverlay(o) && o.canBecomeKeyWindow) {
      [o makeKeyWindow];
      return;
    }
  }
}

static BOOL ShouldSuppressOverlay(NSWindow* child) {
  if (IsSuppressedOverlay(child)) {
    return YES;
  }
  if ([objc_getAssociatedObject(child, kKeptChromeUIWindowKey) boolValue]) {
    return NO;
  }
  NSWindow* parent = child.parentWindow;
  if (!parent || !IsGhost(parent) || IsGhost(child) || ![NSStringFromClass(child.class) containsString:@"NativeWidget"] ||
      ![GhostOwner(parent) hasForeignWindow]) {
    return NO;
  }
  const DewChromeUIPlacement placement = ChromeUIPlacement(child, parent);
  if (placement == DewChromeUIKept) {
    objc_setAssociatedObject(child, kKeptChromeUIWindowKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [GhostOwner(parent) countChromeUIWindow:@"kept"];
    Log("adopted Chrome window: keeping its dialog / location-bar bubble %s %s", NSStringFromClass(child.class).UTF8String,
        NSStringFromRect(child.frame).UTF8String);
    return NO;
  }
  // In the band it is a toolbar bubble, clickable yet or not (some take the mouse only after their show animation);
  // outside it, a non-interactive overlay.
  const BOOL bubble = placement == DewChromeUIHidden;
  if (!bubble && !child.ignoresMouseEvents) {
    return NO;
  }
  objc_setAssociatedObject(child, kSuppressedOverlayKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [GhostOwner(parent) countChromeUIWindow:bubble ? @"bubble" : @"overlay"];
  Log("adopted Chrome window: hiding its %s %s %s", bubble ? "bubble anchored in Chrome's hidden toolbar" : "non-interactive overlay",
      NSStringFromClass(child.class).UTF8String, NSStringFromRect(child.frame).UTF8String);
  if (bubble) {
    child.ignoresMouseEvents = YES;
    if (child.isKeyWindow) {
      HandKeyBack(child);  // Chrome activated the bubble when it showed it
    }
  }
  return YES;
}

// A transparent ghost window sits below its host so WindowServer does not composite its hidden titlebar backdrop
// layer above the host's playing video surface. If Chromium attaches a kept interactive child widget (dialog,
// location-bar bubble, chooser) to the ghost, temporarily promote the ghost above the host until that child closes.
// Side-effect-free: reads only the suppression flag already set by addChildWindow:/setAlphaValue:.
static NSWindowOrderingMode GhostDesiredOrder(NSWindow* ghost) {
  for (NSWindow* child in ghost.childWindows) {
    if (!IsSuppressedOverlay(child)) {
      return NSWindowAbove;
    }
  }
  return NSWindowBelow;
}

static void SyncGhostWindowOrder(NSWindow* ghost, NSWindow* host) {
  if (!ghost || !host || ghost == host || !IsGhost(ghost)) {
    return;
  }
  if ([objc_getAssociatedObject(ghost, kGhostOrderSyncingKey) boolValue]) {
    return;
  }
  const NSWindowOrderingMode desired = GhostDesiredOrder(ghost);
  NSNumber* applied = objc_getAssociatedObject(ghost, kGhostAppliedOrderKey);
  if (applied && applied.integerValue == desired) {
    return;
  }
  objc_setAssociatedObject(ghost, kGhostOrderSyncingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(ghost, kGhostAppliedOrderKey, @(desired), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  SetGhostOrderingAllowed(ghost, YES);
  // AppKit keeps the order a child window was added with: adding it again to the same parent doesn't change it, and
  // AppKit puts it back after an -orderWindow:relativeTo:. So the ghost comes off its host first. Without that it stayed
  // below with a dialog on it: print preview's sheet sat behind Dew's window with the keyboard, the page dimmed by
  // Chromium's scrim and nothing to see or click until Esc.
  if (ghost.parentWindow == host) {
    [host removeChildWindow:ghost];
  }
  [host addChildWindow:ghost ordered:desired];
  if (host.isVisible) {
    [ghost orderWindow:desired relativeTo:host.windowNumber];
  }
  SetGhostOrderingAllowed(ghost, NO);
  objc_setAssociatedObject(ghost, kGhostOrderSyncingKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

// Every live browser (weak): pages that share a renderer see each other's JS dialogs ("Not responding").
static NSHashTable<DewBrowser*>* LiveBrowsers() {
  static NSHashTable<DewBrowser*>* live = [NSHashTable weakObjectsHashTable];
  return live;
}

// Windows whose shell is sliding (`+setGhostMovesHeld:forWindow:`).
static NSHashTable<NSWindow*>* GhostMovesHeldWindows() {
  static NSHashTable* t = [NSHashTable weakObjectsHashTable];
  return t;
}

// Windows brought forward from another desktop, their ghosts off them meanwhile (`+setGhostsOff:forWindow:`).
static NSHashTable<NSWindow*>* GhostsOffWindows() {
  static NSHashTable* t = [NSHashTable weakObjectsHashTable];
  return t;
}

static NSHashTable<DewBrowser*>* PendingForeignAdoptions() {
  static NSHashTable* t = [NSHashTable weakObjectsHashTable];
  return t;
}

// YES if `w` is a ghost, or became one because a pending foreign browser lives in it.
static BOOL IsOrClaimGhost(NSWindow* w) {
  if (IsGhost(w)) {
    return YES;
  }
  if (PendingForeignAdoptions().count == 0) {
    return NO;
  }
  for (DewBrowser* b in PendingForeignAdoptions().allObjects) {
    if ([b claimForeignWindow:w]) {
      return YES;
    }
  }
  return NO;
}

static void InstallGhostWindowHooks(Class cls) {
  // Never key, except during DewBrowser.activate (a synchronous key round-trip that makes Chrome's
  // BrowserList::SetLastActive follow the Dew tab).
  Hook(cls, @selector(canBecomeKeyWindow), ^id(IMP orig) {
    return ^BOOL(NSWindow* self) {
      if (IsGhost(self)) {
        return GhostKeyAllowed(self);
      }
      if (IsSuppressedOverlay(self) && ShouldSuppressOverlay(self)) {
        return NO;
      }
      return ((BOOL(*)(id, SEL))orig)(self, @selector(canBecomeKeyWindow));
    };
  });
  Hook(cls, @selector(canBecomeMainWindow), ^id(IMP orig) {
    return ^BOOL(NSWindow* self) {
      if (IsGhost(self)) {
        return NO;
      }
      return ((BOOL(*)(id, SEL))orig)(self, @selector(canBecomeMainWindow));
    };
  });
  Hook(cls, @selector(becomeKeyWindow), ^id(IMP orig) {
    return ^(NSWindow* self) {
      ((void (*)(id, SEL))orig)(self, @selector(becomeKeyWindow));
      if (IsGhost(self) && !GhostKeyAllowed(self)) {
        // Should be impossible (canBecomeKeyWindow == NO); hand key status straight back.
        g_unintendedGhostKeyCount++;
        Log("ghost window became key (count=%ld); restoring", (long)g_unintendedGhostKeyCount);
        NSWindow* parent = self.parentWindow;
        dispatch_async(dispatch_get_main_queue(), ^{
          if (parent.isVisible && parent.canBecomeKeyWindow) {
            [parent makeKeyWindow];
          } else if (NSApp.mainWindow && NSApp.mainWindow != self) {
            [NSApp.mainWindow makeKeyWindow];
          }
        });
      }
    };
  });
  Hook(cls, @selector(makeKeyWindow), ^id(IMP orig) {
    return ^(NSWindow* self) {
      if (IsGhost(self) && !GhostKeyAllowed(self)) {
        return;
      }
      if (IsSuppressedOverlay(self) && ShouldSuppressOverlay(self)) {
        return;
      }
      ((void (*)(id, SEL))orig)(self, @selector(makeKeyWindow));
    };
  });
  Hook(cls, @selector(makeMainWindow), ^id(IMP orig) {
    return ^(NSWindow* self) {
      if (IsGhost(self)) {
        return;
      }
      ((void (*)(id, SEL))orig)(self, @selector(makeMainWindow));
    };
  });
  // Chromium asks to activate the window (window.focus(), PiP "back to tab", extension tabs.update...):
  // never reorder/activate the ghost; tell the owner, which asks the app.
  Hook(cls, @selector(makeKeyAndOrderFront:), ^id(IMP orig) {
    return ^(NSWindow* self, id sender) {
      const BOOL wasGhost = IsGhost(self);
      if (!wasGhost && self.parentWindow && ShouldSuppressOverlay(self)) {
        self.alphaValue = 0.0;
        [self orderFront:sender];  // a bubble in an adopted window's hidden Chrome UI: shown (transparent), never key
        NSWindow* parent = self.parentWindow;
        if (parent && IsGhost(parent)) {
          if (NSWindow* host = parent.parentWindow) {
            SyncGhostWindowOrder(parent, host);
          }
        }
        return;
      }
      if (!wasGhost && !IsOrClaimGhost(self)) {
        ((void (*)(id, SEL, id))orig)(self, @selector(makeKeyAndOrderFront:), sender);
        return;
      }
      if (wasGhost) {
        [GhostOwner(self) ghostActivationRequested];
      }
    };
  });
  // Chromium activates the app before showing a widget unless the window is activation-independent: ghosts are
  // (the app decides about activation).
  Hook(cls, NSSelectorFromString(@"activationIndependence"), ^id(IMP orig) {
    return ^bool(NSWindow* self) {
      if (IsOrClaimGhost(self)) {
        return true;
      }
      // Dew alone decides when it comes forward: Chromium activates the app to show a window (a dialog, a
      // chooser, DevTools…) unless the window is activation-independent, past AppActivation. While Dew isn't the
      // active app, or the app keeps itself from activating (dev instances, background test runs, a `dew` command
      // running), every Chromium window is: it opens behind the app in front (measured: an inactive app's
      // makeKeyAndOrderFront: lands below the active app's windows), without the keyboard. With Dew in front nothing
      // changes.
      // The user is working in Dew also when one of its non-activating panels has the keyboard without the app being
      // active (a page in Picture-in-Picture, ⌥⌘N's bar): what that page opens shows as Chromium shows it.
      if ((!NSApp.isActive && !UserWorksInDewPanel()) || !DewAppMayActivate()) {
        if (![objc_getAssociatedObject(self, kShownBehindKey) boolValue]) {
          objc_setAssociatedObject(self, kShownBehindKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
          Log("chromium window %s shown without activating the app (%s)", NSStringFromClass(self.class).UTF8String,
              NSApp.isActive ? "activation suppressed" : "Dew is in the background");
        }
        if (!NSApp.isActive) {
          RememberShownBehind(self);
        }
        return true;
      }
      return ((bool (*)(id, SEL))orig)(self, NSSelectorFromString(@"activationIndependence"));
    };
  });
  // Chromium setting the frame of a window it created (`foreignWindowSetFrame:`): before reparenting, that's the size
  // Chrome lays it out at (the popup card's size, should the web contents not be seen in it); after, an extension
  // resizing its popup window (`chrome.windows.update` width / height, the page's `window.resizeTo`), which the card
  // follows. Chromium's NativeWidgetNSWindowBridge::SetBounds goes through setFrame:display:animate:; Dew's syncGeometry
  // uses setFrame:display: and marks itself anyway.
  Hook(cls, @selector(setFrame:display:animate:), ^id(IMP orig) {
    return ^(NSWindow* self, NSRect frame, BOOL display, BOOL animate) {
      ((void (*)(id, SEL, NSRect, BOOL, BOOL))orig)(self, @selector(setFrame:display:animate:), frame, display, animate);
      if (IsGhost(self)) {
        [GhostOwner(self) foreignWindowSetFrame:frame];
      }
    };
  });
  // Chromium's inactive show (orderWindow:NSWindowBelow / orderFrontKeepWindowKeyState). Only blocks ordering a ghost
  // in from off screen without a parent — i.e. not Dew's own ordering (allowed flag) nor AppKit re-ordering
  // child windows.
  Hook(cls, @selector(orderWindow:relativeTo:), ^id(IMP orig) {
    return ^(NSWindow* self, NSWindowOrderingMode place, NSInteger other) {
      if (place != NSWindowOut && !self.isVisible && !self.parentWindow && !GhostOrderingAllowed(self) &&
          IsOrClaimGhost(self)) {
        return;
      }
      ((void (*)(id, SEL, NSWindowOrderingMode, NSInteger))orig)(self, @selector(orderWindow:relativeTo:), place, other);
    };
  });
  // A ghost is always fully transparent, whatever Chromium restores (e.g. its pending alpha after the first frame);
  // so are the non-interactive overlays of adopted Chrome windows (the status bubble).
  Hook(cls, @selector(setAlphaValue:), ^id(IMP orig) {
    return ^(NSWindow* self, CGFloat alpha) {
      const BOOL hide = IsGhost(self) || ShouldSuppressOverlay(self);
      ((void (*)(id, SEL, CGFloat))orig)(self, @selector(setAlphaValue:), hide ? 0.0 : alpha);
      if (IsSuppressedOverlay(self)) {
        NSWindow* parent = self.parentWindow;
        if (parent && IsGhost(parent)) {
          if (NSWindow* host = parent.parentWindow) {
            SyncGhostWindowOrder(parent, host);
          }
        }
      }
    };
  });
  // Click-through stays for a hidden overlay or bubble of an adopted Chrome window (Chromium makes a widget take the
  // mouse again once its show animation ends: the zoom bubble, measured, was transparent but clickable 20 ms after it
  // showed).
  Hook(cls, @selector(setIgnoresMouseEvents:), ^id(IMP orig) {
    return ^(NSWindow* self, BOOL ignores) {
      const BOOL hidden = !ignores && !IsGhost(self) && IsSuppressedOverlay(self) && ShouldSuppressOverlay(self);
      ((void (*)(id, SEL, BOOL))orig)(self, @selector(setIgnoresMouseEvents:), ignores || hidden);
    };
  });
  Hook(cls, @selector(addChildWindow:ordered:), ^id(IMP orig) {
    return ^(NSWindow* self, NSWindow* child, NSWindowOrderingMode place) {
      ((void (*)(id, SEL, NSWindow*, NSWindowOrderingMode))orig)(self, @selector(addChildWindow:ordered:), child, place);
      if (IsGhost(self) && child) {
        if (ShouldSuppressOverlay(child)) {
          child.alphaValue = 0.0;
        } else if (NSWindow* host = self.parentWindow) {
          SyncGhostWindowOrder(self, host);
        }
      }
    };
  });
  Hook(cls, @selector(removeChildWindow:), ^id(IMP orig) {
    return ^(NSWindow* self, NSWindow* child) {
      ((void (*)(id, SEL, NSWindow*))orig)(self, @selector(removeChildWindow:), child);
      if (IsGhost(self)) {
        if (NSWindow* host = self.parentWindow) {
          SyncGhostWindowOrder(self, host);
        }
      }
    };
  });
  for (NSString* name in @[ @"orderFront:", @"orderFrontRegardless" ]) {
    SEL sel = NSSelectorFromString(name);
    BOOL hasArg = [name hasSuffix:@":"];
    Hook(cls, sel, ^id(IMP orig) {
      if (hasArg) {
        return ^(NSWindow* self, id sender) {
          if (IsOrClaimGhost(self) && !GhostOrderingAllowed(self)) {
            return;
          }
          ((void (*)(id, SEL, id))orig)(self, sel, sender);
        };
      }
      return ^(NSWindow* self) {
        if (IsOrClaimGhost(self) && !GhostOrderingAllowed(self)) {
          return;
        }
        ((void (*)(id, SEL))orig)(self, sel);
      };
    });
  }
  // A ghost goes wherever its host window is, a window in macOS full screen included, and never has a Space of its own.
  // Chrome gives the windows it makes itself (an extension's chrome.windows.create, a page's tab) full-screen-primary
  // behavior as it creates them (their first size limits): with that, a Chrome window shown while Dew's window was in
  // full screen went into full screen itself, on a new Space, and macOS switched to it (alpha 0: an empty Space), away
  // from the window showing its card. Not managed either: out of Mission Control. Chrome writes the behavior again
  // later, and this keeps each write a ghost's: a new parent or none (managed, not transient), a window level
  // (managed), and leaving existing full-screen Spaces (primary, not auxiliary).
  Hook(cls, @selector(setCollectionBehavior:), ^id(IMP orig) {
    return ^(NSWindow* self, NSWindowCollectionBehavior behavior) {
      if (IsGhost(self)) {
        behavior = (behavior & ~(NSWindowCollectionBehaviorManaged | NSWindowCollectionBehaviorFullScreenPrimary |
                                 NSWindowCollectionBehaviorFullScreenNone)) |
                   NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle |
                   NSWindowCollectionBehaviorFullScreenAuxiliary;
      }
      ((void (*)(id, SEL, NSWindowCollectionBehavior))orig)(self, @selector(setCollectionBehavior:), behavior);
    };
  });
  // HTML fullscreen must be presented by Dew UI, never by fullscreening the invisible ghost.
  // Emulate the AppKit transition so Chromium's fullscreen state machine completes without the window changing.
  Hook(cls, @selector(toggleFullScreen:), ^id(IMP orig) {
    return ^(NSWindow* self, id sender) {
      if (!IsGhost(self)) {
        ((void (*)(id, SEL, id))orig)(self, @selector(toggleFullScreen:), sender);
        return;
      }
      BOOL entering = ![objc_getAssociatedObject(self, kGhostFullscreenKey) boolValue];
      __weak NSWindow* weakSelf = self;
      dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow* w = weakSelf;
        if (!w) {
          return;
        }
        id delegate = w.delegate;
        NSNotification* will = [NSNotification
            notificationWithName:entering ? NSWindowWillEnterFullScreenNotification : NSWindowWillExitFullScreenNotification
                          object:w];
        NSNotification* did = [NSNotification
            notificationWithName:entering ? NSWindowDidEnterFullScreenNotification : NSWindowDidExitFullScreenNotification
                          object:w];
        SEL willSel = entering ? @selector(windowWillEnterFullScreen:) : @selector(windowWillExitFullScreen:);
        SEL didSel = entering ? @selector(windowDidEnterFullScreen:) : @selector(windowDidExitFullScreen:);
        if ([delegate respondsToSelector:willSel]) {
          ((void (*)(id, SEL, id))objc_msgSend)(delegate, willSel, will);
        }
        objc_setAssociatedObject(w, kGhostFullscreenKey, @(entering), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([delegate respondsToSelector:didSel]) {
          ((void (*)(id, SEL, id))objc_msgSend)(delegate, didSel, did);
        }
      });
    };
  });
}

// Observes subviews Chromium adds to the ghost's content view (a re-attached WebContentsViewCocoa after a
// WebContents swap, or any other native view) so the browser can move them back into its host view.
static void InstallContentViewHooks(Class cls) {
  Hook(cls, @selector(didAddSubview:), ^id(IMP orig) {
    return ^(NSView* self, NSView* sub) {
      ((void (*)(id, SEL, id))orig)(self, @selector(didAddSubview:), sub);
      DewBrowser* owner = self.window ? GhostOwner(self.window) : nil;
      if (owner) {
        __weak DewBrowser* weakOwner = owner;
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
          [weakOwner performSelector:@selector(ghostContentChanged)];
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
      }
    };
  });
}

// Layout changes of an adopted Chrome window followed per second (followForeignLayout); tests lower it.
static NSInteger g_foreignLayoutBurstLimit = 10;

void DewSetForeignLayoutBurstLimit(NSInteger limit) {
  g_foreignLayoutBurstLimit = MAX(1, limit);
}

NSInteger DewUnintendedGhostKeyCount() {
  return g_unintendedGhostKeyCount;
}

BOOL DewIsGhostWindow(NSWindow* window) {
  return window && IsGhost(window);
}

BOOL DewAnyHostWindowHoldingGhostMoves(void) {
  if (g_activeDividerResizes > 0 || GhostMovesHeldWindows().anyObject != nil) {
    return YES;
  }
  for (NSWindow* w in NSApp.windows) {
    if (w.inLiveResize) {
      return YES;
    }
  }
  return NO;
}

NSInteger DewGhostWindowCount() {
  NSInteger n = 0;
  for (NSWindow* w in NSApp.windows) {
    if (IsGhost(w) && w.isVisible) {
      n++;
    }
  }
  return n;
}

// RenderWidgetHostViewCocoa: drop hover/move events while the owner ignores mouse moves (modals / floating
// sidebar over the page). Tracking areas fire regardless of overlaying views.
static const void* kRWHVOwnerKey = &kRWHVOwnerKey;
// The page containers -setVisible:NO is hiding with the keyboard focus inside (a stack: a hide can run inside another).
// Their views have no next key view meanwhile, so AppKit gives the focus to the window instead of searching the whole
// window for one. Main thread only.
static NSMutableArray<NSView*>* HidingFocusedContainers() {
  static NSMutableArray<NSView*>* containers = [NSMutableArray array];
  return containers;
}
static NSUInteger g_keySearchesSkipped = 0;
static BOOL SkipsKeySearch(NSView* view) {
  for (NSView* container in HidingFocusedContainers()) {
    if (view == container || [view isDescendantOf:container]) {
      ++g_keySearchesSkipped;
      return YES;
    }
  }
  return NO;
}
// Chromium's `_hasOpenMouseDown` (a drag started in this page keeps its events); nil when there's no such BOOL ivar.
static NSNumber* RWHVHasOpenMouseDown(NSView* rwhv) {
  Ivar iv = class_getInstanceVariable(rwhv.class, "_hasOpenMouseDown");
  const char* type = iv ? ivar_getTypeEncoding(iv) : nullptr;
  if (!type || (type[0] != 'c' && type[0] != 'B')) {
    return nil;
  }
  return @(*(BOOL*)((uint8_t*)(__bridge void*)rwhv + ivar_getOffset(iv)));
}

// What Chromium's -shouldIgnoreMouseEvent: asks the window's content view, asked of what's over it: Dew's layers beside
// the content view in the frame view marked `dew.layerOverContent` (the command layer, CommandLayer.swift, and the
// toast layer, ToastLayerHost.swift), so never AppKit's title bar over a page's top. Asked of the content view, a page
// under a layer would be what the pointer is over: a page under the command bar's backdrop would take the pointer's
// moves. Nil when no layer takes the point (Chromium's own answer stands).
static NSView* HitOverContentView(NSWindow* w, NSPoint pointInWindow) {
  NSView* content = w.contentView;
  NSView* frame = content.superview;
  if (!frame) {
    return nil;
  }
  NSArray<NSView*>* subviews = frame.subviews;
  NSUInteger own = [subviews indexOfObjectIdenticalTo:content];
  if (own == NSNotFound) {
    return nil;
  }
  const NSPoint point = [frame convertPoint:pointInWindow fromView:nil];
  for (NSUInteger i = subviews.count; i > own + 1; --i) {
    NSView* layer = subviews[i - 1];
    if (layer.isHidden || ![layer.identifier isEqualToString:@"dew.layerOverContent"]) {
      continue;
    }
    if (NSView* hit = [layer hitTest:point]) {
      return hit;
    }
  }
  return nil;
}

// Chromium 156's `enum class AcceptMouseEvents` (content/public/browser/render_widget_host_view_mac_delegate.h), what
// -acceptsMouseEventsOption returns (an int underneath).
enum : int {
  kAcceptMouseEventsWhenInActiveWindow = 0,   // only when the window is active
  kAcceptMouseEventsWhenInActiveApp = 1,      // when any window of the app is active
  kAcceptMouseEventsAlways = 2,
};

// Chromium's walk in -shouldIgnoreMouseEvent: from `hit`: another page's view on the way (a drag of this page aside),
// or not this page's view.
static BOOL RWHVIgnoresHit(NSView* rwhv, NSView* hit, BOOL openMouseDown) {
  BOOL hitSelf = NO;
  for (NSView* v = hit; v; v = v.superview) {
    if (v == rwhv) {
      hitSelf = YES;
    }
    if ([v isKindOfClass:rwhv.class] && v != rwhv && !openMouseDown) {
      return YES;
    }
  }
  return !hitSelf && !openMouseDown;
}

// The page under `rwhv` ignores the pointer now: something of Dew's covers it (`-setIgnoresMouseMoves:`).
static BOOL RWHVShielded(NSView* rwhv) {
  DewWeakBox* box = objc_getAssociatedObject(rwhv, kRWHVOwnerKey);
  DewBrowser* owner = box.value;
  return owner && [owner ignoresMouseMoves];
}

// Up around `-makeChromeLastActive`'s synthetic activation while one of Dew's text fields has the keys
// (`DewPageFocusHeld`, `-[DewEngineCore holdsPageFocus]`): Chromium restores focus to the page as its widget activates
// (`[window makeFirstResponder:]` on the page's view), and AppKit ends the field's editing (a sidebar rename) before it
// asks the page. The window's own gate refuses the page then (`MainWindow.acceptsResponder`), before anything resigns.
static BOOL gPageFocusHeld = NO;

BOOL dew::DewPageFocusHeld(void) {
  return gPageFocusHeld;
}

static void InstallRWHVHooks(Class cls) {
  SEL ignoreSel = NSSelectorFromString(@"shouldIgnoreMouseEvent:");
  Hook(cls, ignoreSel, ^id(IMP orig) {
    return ^BOOL(NSView* self, NSEvent* e) {
      const BOOL ignore = ((BOOL (*)(id, SEL, id))orig)(self, ignoreSel, e);
      NSWindow* w = self.window;
      NSView* over = w ? HitOverContentView(w, e.locationInWindow) : nil;
      NSNumber* openMouseDown = over ? RWHVHasOpenMouseDown(self) : nil;
      if (!over || !openMouseDown) {
        return ignore;
      }
      // Chromium's AcceptMouseEvents policy first, as it does before its walk: a move in a window or app it doesn't take
      // them in stays dropped. Unknown: Chromium's answer stands.
      if (e.type == NSEventTypeMouseMoved) {
        SEL optionSel = NSSelectorFromString(@"acceptsMouseEventsOption");
        if (![self respondsToSelector:optionSel]) {
          return ignore;
        }
        const int option = ((int (*)(id, SEL))objc_msgSend)(self, optionSel);
        if (option == kAcceptMouseEventsWhenInActiveWindow && !w.isMainWindow && !w.isKeyWindow) {
          return YES;
        }
        if (option == kAcceptMouseEventsWhenInActiveApp && !NSApp.isActive) {
          return YES;
        }
        if (option < kAcceptMouseEventsWhenInActiveWindow || option > kAcceptMouseEventsAlways) {
          return ignore;
        }
      }
      return RWHVIgnoresHit(self, over, openMouseDown.boolValue);
    };
  });
  for (NSString* name in @[ @"nextValidKeyView", @"previousValidKeyView" ]) {
    SEL keySel = NSSelectorFromString(name);
    Hook(cls, keySel, ^id(IMP orig) {
      return ^NSView*(NSView* self) {
        if (HidingFocusedContainers().count && SkipsKeySearch(self)) {
          return nil;
        }
        return ((NSView * (*)(id, SEL)) orig)(self, keySel);
      };
    });
  }
  for (NSString* selName in @[ @"mouseMoved:", @"mouseEntered:", @"mouseExited:" ]) {
    SEL sel = NSSelectorFromString(selName);
    Hook(cls, sel, ^id(IMP orig) {
      return ^(NSView* self, NSEvent* e) {
        if (RWHVShielded(self)) {
          return;
        }
        ((void (*)(id, SEL, id))orig)(self, sel, e);
      };
    });
  }
  // A covered page's pointer stays under what covers it. Chromium keeps a cursor rect over the page's whole visible rect
  // with the page's last cursor, and Dew's layers beside the root over the page (Settings and the other command modals)
  // set no pointer of their own over their empty parts: the page's showed there, and a page that had hidden it
  // (`cursor: none`, a video player when idle) left the pointer invisible over them, never updated since the covered
  // page gets no moves. Covered, the page adds no cursor rect, and sets no cursor: not
  // one it sends meanwhile, nor Chromium 158's re-set on a move (both ask `-shouldChangeCurrentCursor`; without that
  // method the hook isn't installed). `-setIgnoresMouseMoves:` rebuilds its rects when that changes.
  SEL rectsSel = @selector(resetCursorRects);
  Hook(cls, rectsSel, ^id(IMP orig) {
    return ^(NSView* self) {
      if (RWHVShielded(self)) {
        return;
      }
      ((void (*)(id, SEL))orig)(self, rectsSel);
    };
  });
  SEL changeSel = NSSelectorFromString(@"shouldChangeCurrentCursor");
  Hook(cls, changeSel, ^id(IMP orig) {
    return ^BOOL(NSView* self) {
      if (RWHVShielded(self)) {
        return NO;
      }
      return ((BOOL (*)(id, SEL))orig)(self, changeSel);
    };
  });
}

// Every view of class `cls` under `root` (to the same depth as FindSubviewOfClass), not looking inside one found.
static void CollectSubviewsOfClass(NSView* root, NSString* cls, int depth, NSMutableArray<NSView*>* out) {
  if (!root || depth > 8) {
    return;
  }
  for (NSView* v in root.subviews) {
    if ([NSStringFromClass(v.class) isEqualToString:cls]) {
      [out addObject:v];
    } else {
      CollectSubviewsOfClass(v, cls, depth + 1, out);
    }
  }
}

static NSView* FindSubviewOfClass(NSView* root, NSString* cls, int depth) {
  if (!root || depth > 8) {
    return nil;
  }
  for (NSView* v in root.subviews) {
    if ([NSStringFromClass(v.class) isEqualToString:cls]) {
      return v;
    }
  }
  for (NSView* v in root.subviews) {
    NSView* r = FindSubviewOfClass(v, cls, depth + 1);
    if (r) {
      return r;
    }
  }
  return nil;
}

// MARK: - Host view

// The page's container: no next key view while it hides with the focus in it (HidingFocusedContainers).
@interface DewPageContainerView : NSView
@end

@implementation DewPageContainerView
- (NSView*)nextValidKeyView {
  return HidingFocusedContainers().count && SkipsKeySearch(self) ? nil : [super nextValidKeyView];
}

- (NSView*)previousValidKeyView {
  return HidingFocusedContainers().count && SkipsKeySearch(self) ? nil : [super previousValidKeyView];
}
@end

@interface DewHostView : NSView
@property(nonatomic, weak) DewBrowser* owner;
- (void)captureWindowHorizontalBounds;
@end

@interface DewBrowser (HostView)
- (void)hostViewGeometryChanged;
- (NSView*)containerHeldFromLayout;
- (BOOL)isDividerResizeActive;
- (void)hostViewWindowChanged;
- (void)hostViewVisibilityChanged;
- (void)ghostContentChanged;
@end

@implementation DewHostView {
  NSMutableArray<NSView*>* _observedAncestors;
  __weak NSView* _maskHeld;  // the container whose mask keeps its top-left (`containerHeldFromLayout`), if any
  BOOL _hasLastWindowX;
  CGFloat _lastWindowMinX;
  CGFloat _lastWindowMaxX;
}

- (void)captureWindowHorizontalBounds {
  if (!self.window) {
    _hasLastWindowX = NO;
    return;
  }
  const NSRect inWin = [self convertRect:self.bounds toView:nil];
  _lastWindowMinX = NSMinX(inWin);
  _lastWindowMaxX = NSMaxX(inWin);
  _hasLastWindowX = YES;
}

- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.wantsLayer = YES;
    self.layer.opaque = YES;
    self.layer.masksToBounds = YES;
    _observedAncestors = [NSMutableArray array];
  }
  return self;
}

- (BOOL)isOpaque {
  return YES;  // its layer is always an opaque color: the page's canvas or white (`updateHostBackground`)
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];
  [self.owner hostViewGeometryChanged];
}

// The page's frame changed (a layout pass: a shell motion's frame, a split divider, a window resize): its container
// isn't resized with it here. Resizing it resized the web contents, and Chromium's page view resized its surface and told
// the renderer, inside the root layout. `-[DewBrowser syncGeometry]` sizes it after
// that commit, once per pass, to the last frame (`scheduleGeometrySync`), just before the ghost window it sizes there too. What the frame shows doesn't change: the
// page's picture is drawn at the ghost's size (the window's compositor), and the ghost already followed after the commit;
// the ghost's resize, not this one, is what holds Chromium's next commit until it has drawn (`CATransactionCoordinator`,
// Chromium's window bridge only). The renderer hears of the new size that much later. The container keeps its top-left
// meanwhile; where it's smaller than the page, the host's background shows, as it does until the ghost's picture grows.
// The container's mask is read only here: it is set when the hold starts or ends, not twice per held resize.
- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
  NSView* held = [self.owner containerHeldFromLayout];
  if (_maskHeld && _maskHeld != held) {
    _maskHeld.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;  // as the container is made
    _maskHeld = nil;
  }
  if (held) {
    NSAutoresizingMaskOptions mask = NSViewMinYMargin;  // this view isn't flipped: a flexible bottom margin keeps its top
    if ([self.owner isDividerResizeActive] && self.window && _hasLastWindowX && fabs(self.bounds.size.width - oldSize.width) >= 0.01) {
      const NSRect inWin = [self convertRect:self.bounds toView:nil];
      // Left-edge divider move (left sidebar or Side Page split handle): the right edge stays fixed on screen, so
      // keep the held container pinned to the right edge until Chromium commits the new width.
      if (fabs(NSMaxX(inWin) - _lastWindowMaxX) < 0.5 && fabs(NSMinX(inWin) - _lastWindowMinX) >= 0.5) {
        mask = NSViewMinXMargin | NSViewMinYMargin;
      }
    }
    if (_maskHeld != held || held.autoresizingMask != mask) {
      held.autoresizingMask = mask;
      _maskHeld = held;
    }
  }
  [super resizeSubviewsWithOldSize:oldSize];
  if ([self.owner isDividerResizeActive]) { [self captureWindowHorizontalBounds]; }
}

- (void)setFrameOrigin:(NSPoint)newOrigin {
  [super setFrameOrigin:newOrigin];
  [self.owner hostViewGeometryChanged];
}

- (void)viewWillMoveToWindow:(NSWindow*)newWindow {
  [self stopObservingAncestors];
  [super viewWillMoveToWindow:newWindow];
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  [self syncObservedAncestors];
  [self.owner hostViewWindowChanged];
}

- (void)viewDidMoveToSuperview {
  [super viewDidMoveToSuperview];
  [self syncObservedAncestors];
  [self.owner hostViewGeometryChanged];
}

- (void)viewDidHide {
  [super viewDidHide];
  [self.owner hostViewVisibilityChanged];
}

- (void)viewDidUnhide {
  [super viewDidUnhide];
  [self.owner hostViewVisibilityChanged];
}

// Any ancestor moving/resizing (sidebar resize, SwiftUI layout, split panes, scroll) moves us on screen.
// Avoids unregistering and re-registering identical superview chains when AppKit fires both viewDidMoveToWindow and
// viewDidMoveToSuperview back-to-back on addSubview:.
- (void)syncObservedAncestors {
  if (!self.window) {
    if (_observedAncestors.count) {
      [self stopObservingAncestors];
    }
    return;
  }
  NSUInteger count = 0;
  BOOL same = YES;
  for (NSView* v = self.superview; v; v = v.superview) {
    if (count >= _observedAncestors.count || _observedAncestors[count] != v) {
      same = NO;
      break;
    }
    ++count;
  }
  if (same && count == _observedAncestors.count) {
    return;
  }
  [self stopObservingAncestors];
  NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
  for (NSView* v = self.superview; v; v = v.superview) {
    [_observedAncestors addObject:v];
    [nc addObserver:self selector:@selector(ancestorChanged:) name:NSViewFrameDidChangeNotification object:v];
    [nc addObserver:self selector:@selector(ancestorChanged:) name:NSViewBoundsDidChangeNotification object:v];
  }
}

- (void)stopObservingAncestors {
  NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
  for (NSView* v in _observedAncestors) {
    [nc removeObserver:self name:NSViewFrameDidChangeNotification object:v];
    [nc removeObserver:self name:NSViewBoundsDidChangeNotification object:v];
  }
  [_observedAncestors removeAllObjects];
}

- (void)ancestorChanged:(NSNotification*)note {
  [self.owner hostViewGeometryChanged];
}

- (void)dealloc {
  [self stopObservingAncestors];
}
@end

// MARK: - DewBrowser

namespace {
struct PendingPopup {
  __strong DewBrowser* child;
  DewDisposition disposition;
  __strong DewPopupFeatures* features;
};
}  // namespace

/// A frame's media session: its JSON as the helper's observer wrote it (never ""), and when it last started playing (a
/// counter; 0 while it never did).
struct MediaSessionFrame {
  std::string json;
  bool playing = false;
  uint64_t started = 0;
};

/// A `rendererProcessIDsWithCompletion:` waiting for its frames' answers.
struct ProcessQuery {
  std::set<int> pids;
  size_t pending = 0;
  /// The frames asked, and those that answered: one asked that didn't answer in time counts with its last answer.
  std::vector<std::string> asked;
  std::set<std::string> answered;
  void (^completion)(NSArray<NSNumber*>*) = nil;
};

namespace {
// Flat DevTools sessions Dew attached to a page for a client outside Dew (`dew cdp`), and the sessions each one
// attached in turn (its frames and workers): session id → the attached one's id. Read on whatever thread CEF delivers
// messages on, written there and on the main thread.
struct RoutedDevToolsSessions {
  std::mutex lock;
  std::map<std::string, std::string> roots;

  bool Empty() {
    std::lock_guard<std::mutex> guard(lock);
    return roots.empty();
  }
  std::string RootFor(const std::string& session) {
    std::lock_guard<std::mutex> guard(lock);
    auto it = roots.find(session);
    return it == roots.end() ? std::string() : it->second;
  }
  void Add(const std::string& session, const std::string& root) {
    std::lock_guard<std::mutex> guard(lock);
    roots[session] = root;
  }
  void Remove(const std::string& session) {
    std::lock_guard<std::mutex> guard(lock);
    roots.erase(session);
  }
  void RemoveRoot(const std::string& root) {
    std::lock_guard<std::mutex> guard(lock);
    for (auto it = roots.begin(); it != roots.end();) {
      it = it->second == root ? roots.erase(it) : std::next(it);
    }
  }
  void Clear() {
    std::lock_guard<std::mutex> guard(lock);
    roots.clear();
  }
};

// The top-level `sessionId` of a protocol message, without parsing the whole of it when it can: Chromium appends it as
// the message's last entry, so a screenshot's megabytes aren't read twice. Empty when the message has none.
std::string TopLevelSessionID(const char* message, size_t size) {
  static const char kKey[] = "\"sessionId\":\"";
  const size_t key = sizeof(kKey) - 1;
  // `…,"sessionId":"<id>"}`: a string right before the last brace is a top-level value (a nested one ends `"}}`).
  if (size > key + 2 && message[size - 1] == '}' && message[size - 2] == '"') {
    const size_t end = size - 2;
    const size_t floor = size > 256 ? size - 256 : 0;
    size_t start = end;
    while (start > floor && message[start - 1] != '"') {
      --start;
    }
    if (start >= floor + key && memcmp(message + start - key, kKey, key) == 0) {
      return std::string(message + start, end - start);
    }
  }
  if (!memmem(message, size, kKey, key)) {
    return std::string();
  }
  NSDictionary* d = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:(void*)message length:size freeWhenDone:NO]
                                                    options:0
                                                      error:nil];
  NSString* sid = [d isKindOfClass:NSDictionary.class] ? d[@"sessionId"] : nil;
  return [sid isKindOfClass:NSString.class] ? ToStd(sid) : std::string();
}
}  // namespace
// A drag of one file over the page, as AppKit delivers it (tests): Chromium's WebContentsViewCocoa reads the dragged files
// from this pasteboard, and its web contents' GetDropData() is what chrome://extensions' drag install reads
// (developerPrivate.notifyDragInstallInProgress). DevTools' Input.dispatchDragEvent reaches the renderer only, without
// that drop data.
@interface DewTestDraggingInfo : NSObject <NSDraggingInfo>
@property(nonatomic, strong) NSPasteboard* pasteboard;
@property(nonatomic) NSPoint location;
@property(nonatomic, weak) NSWindow* window;
@end

@implementation DewTestDraggingInfo
@synthesize draggingFormation;
@synthesize animatesToDestination;
@synthesize numberOfValidItemsForDrop;
- (NSWindow*)draggingDestinationWindow { return self.window; }
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric; }
- (NSPoint)draggingLocation { return self.location; }
- (NSPoint)draggedImageLocation { return self.location; }
- (NSImage*)draggedImage { return nil; }
- (NSPasteboard*)draggingPasteboard { return self.pasteboard; }
- (id)draggingSource { return nil; }
- (NSInteger)draggingSequenceNumber { return 4242; }
- (void)slideDraggedImageTo:(NSPoint)screenPoint {}
- (NSArray<NSString*>*)namesOfPromisedFilesDroppedAtDestination:(NSURL*)dropDestination { return @[]; }
- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)enumOpts
                                  forView:(NSView*)view
                                  classes:(NSArray<Class>*)classArray
                            searchOptions:(NSDictionary<NSPasteboardReadingOptionKey, id>*)searchOptions
                               usingBlock:(void (^)(NSDraggingItem*, NSInteger, BOOL*))block {}
- (NSSpringLoadingHighlight)springLoadingHighlight { return NSSpringLoadingHighlightNone; }
- (void)resetSpringLoading {}
@end

static NSSize g_lastActiveHostSize = {0, 0};
static const char kHostWindowLastVisiblePageAt = 0;

static BOOL DewURLIsOnSite(NSURL* url, NSString* site);

@implementation DewBrowser {
  NSString* _policyMethod;  // the request decidePolicyForURL: is asking about (policyMethod, policyHasBody)
  BOOL _policyHasBody;
  BOOL _policyIsBackForward;  // a history step (Back, Forward, a history menu's entry): policyIsBackForward
  id _testDraggingInfo;    // testDragFileOverPage: (tests)
  NSView* _testDragView;
  __weak DewEngineCore* _engine;
  CefRefPtr<CefRequestContext> _requestContext;
  CefRefPtr<Client> _client;
  CefRefPtr<BrowserViewDelegate> _bvDelegate;
  CefRefPtr<CefBrowserView> _browserView;
  CefRefPtr<CefWindow> _ghostWindow;
  CefRefPtr<CefBrowser> _cefBrowser;
  CefRefPtr<CefRegistration> _devToolsRegistration;
  NSWindow* _ghostNSWindow;
  NSWindow* _parentWindow;  // window the ghost is currently a child of
  __weak NSWindow* _lastHostWindow;
  DewHostView* _hostView;
  NSView* _container;
  NSView* _compositorView;
  NSView* _webContentsView;
  // DevTools docked in this page's own (ghost) window (patch 0057): its web contents view, moved into the container
  // beside the page's like the page's own. Chromium lays both out (the page where the DevTools front end puts it); nil
  // or out of the container once DevTools undocks or closes.
  __weak NSView* _dockedDevToolsView;
  NSInteger _dockedDevToolsAdoptions;
  BOOL _internal;
  // Web Store installs whose call went on to Chrome, which asks Dew itself (patch 0032): id → the page's icon and manifest.
  NSMutableDictionary<NSString*, NSDictionary*>* _storeInstallsAsked;
  BOOL _active;   // visible (contract setVisible)
  BOOL _current;  // activate()d: Chrome's last-active browser
  BOOL _ignoresMouseMoves;
  BOOL _capCamera, _capMic, _capScreen;
  // Patch 0053: running screen shares by id (in start order): kind, shared browser, can switch.
  NSMutableArray<NSArray<NSNumber*>*>* _screenShares;
  DewMediaKinds _grantedMedia;
  NSString* _contentMIMEType;
  NSURL* _hoverURL;
  NSSize _autoSize;
  BOOL _closed;
  // Patch 0026: the renderer's last report of its native form signal (DEW_MSG_NATIVE_FORM_SIGNAL), for diagnostics.
  NSString* _nativeFormSignalRenderer;
  id _hostOcclusionObserver;  // NSArray of notification observers on the host window
  BOOL _loggedOversize;
  BOOL _loggedUnplaceable;  // syncGeometry refused a host view laid out off any screen (logged once per browser)
  BOOL _topSampleInFlight;
  NSUInteger _topColorSampleCount;
  NSUInteger _pageColorReportCount;
  NSUInteger _documentGeneration;
  NSTimeInterval _documentCommittedAt;
  NSTimeInterval _lastTopSampleTime;
  DewTopEdge* _topEdge;
  NSURL* _documentURL;
  NSURL* _topEdgePageURL;  // the main frame's committed URL when the accepted measurement was captured
  NSUInteger _topEdgeSampleSerial;  // counts accepted measurements (color reports alone don't)
  // The page's colors when the last measurement was accepted (the look remembered for `_topEdgePageURL`).
  NSColor* _topEdgeSampleTopColor;
  NSColor* _topEdgeSampleThemeColor;
  NSColor* _topEdgeSampleBackgroundColor;
  BOOL _pageScrolledFromTop;  // from the renderer: the page's top color is sampled only at the top of the document
  // From the renderer while scrolled from the top: what's under the top bar (its layout's color there), or what was
  // under it at the top (`_underBarTop`); neither: unknown.
  NSColor* _underBarColor;
  BOOL _underBarTop;
  // The renderer's key of what's under the bar at the top (its color, or what styles can't tell), and the one the
  // accepted capture was taken with: scrolled, the same key under the bar means the accepted look is still what's there.
  NSString* _topKey;
  NSString* _acceptedTopKey;
  BOOL _topEdgeProvisional;  // the accepted capture saw only the window's default background while the page was loading
  BOOL _pageBackgroundDefault;  // the reported background is the default canvas (the page sets none)
  BOOL _scrollStateKnown;     // the document has said whether it's at its top (nothing is sampled before)
  BOOL _pageScrollSettled;    // the renderer: no scroll of a top-moving scroller lately (and two stable frames)
  NSUInteger _scrollSettles;  // scrolls that ended (settled after moving), counted for the comeback pictures
  NSTimeInterval _lastScrollEventAt;  // uptime when scroll state last changed (for scroll grace)
  BOOL _topDirty;             // the renderer: something at the page's top changed; its new signature is on the way
  NSTimeInterval _topDirtyAt;
  NSTimeInterval _lastDirtyAt, _topChurnSince;  // changes at the top arriving without a pause since then
  double _topChurnInterval;                      // seconds between captures while the top churns (the backoff)
  NSUInteger _topSampleBackoffs;                 // times the backoff lengthened that wait (diagnostics)
  NSUInteger _churnEndCheck;
  // Bumped by anything that makes a capture under way stale: scrolling, reaching or leaving the top, the top changing,
  // a resize or zoom. Checked at a capture's completion and again after the grace.
  NSUInteger _activityGeneration;
  BOOL _topSampleWanted;             // a measurement is due; kept through deferrals and discarded captures
  NSTimeInterval _topSampleNotBefore;  // uptime: a requester's own delay (a first paint, a page shown again)
  NSUInteger _topSamplePump;         // the one pending readiness deadline
  NSUInteger _topSampleFailures;     // failed / unpainted captures in a row (bounded retries)
  NSUInteger _topSampleSurfaceRetries;  // synchronous surface-not-ready retries before first/post-eviction frame
  NSString* _topSignature;           // the renderer's latest signature of what's under the page's top edge
  BOOL _topReusable;
  NSString* _acceptedSignature;      // the signature at the start of the last accepted capture, with its look
  BOOL _acceptedReusable;
  NSTimeInterval _acceptedAt;
  CGFloat _acceptedBacking;
  double _acceptedGutter;
  NSUInteger _topSampleRefresh;      // the pending verification of an accepted measurement
  BOOL _topSampleRefreshArmed;       // YES while a 5 s dynamic verification dispatch_after is pending
  BOOL _topSampleRefreshHeldForVideo;  // YES when active video suppressed/cancelled a pending dynamic verification
  NSUInteger _topDynamicRefreshUnchanged;  // consecutive unchanged dynamic-top verifications (backs off to stop at idle)
  NSUInteger _topSampleReuses, _topSampleInputDeferrals, _topSampleProtectedHolds, _topSampleMotionHolds;
  NSUInteger _focusReleasedOnHide;     // hidden with the keyboard focus in it: AppKit gave it to the window in the hide
  NSUInteger _focusReleasedAfterHide;  // hidden with it: AppKit left it inside, Dew gave it to the window after
  BOOL _topEdgeSampled;
  CGFloat _topEdgeWidth;  // host width (pt) the current measurement was captured at
  double _topEdgeZoom;     // and zoom level
  CGFloat _lastHostWidth;
  NSTimeInterval _lastWidthChangeTime;
  NSUInteger _topSampleGeometryRetries;  // since the last accepted capture (bounded: no perpetual retry loop)
  double _lastTopSampleSurfaceWidth, _lastTopSampleExpectedWidth;  // device px, for diagnostics
  double _scrollbarGutter;  // classic scrollbar's width in CSS px (negative: on the left), from the renderer
  NSUInteger _topEdgeSettleCount;
  NSUInteger _topSampleGeometryDiscards;
  NSUInteger _topSampleScrollDiscards;
  double _topStripAnalysisMicros;  // off-main decode + analysis, cumulative
  // The page's last picture (a small JPEG made off the main thread from the top-color captures) and its address: kept
  // after a crash, shown behind the crash card's frost (`lastPictureData`).
  NSData* _lastPictureData;
  NSURL* _lastPictureURL;
  NSTimeInterval _lastPictureAt;
  NSUInteger _pagePictureCount;
  double _pagePictureMicros;  // off-main, cumulative
  BOOL _thumbnailInFlight;
  BOOL _thumbnailNeeded;
  NSUInteger _thumbnailInFlightGeneration;
  NSUInteger _thumbnailRequestSerial;
  NSUInteger _unresponsiveReports;
  // Dew's own "not responding" watch (Chromium's hang monitor drops its report while a DevTools session is attached
  // to the page, `WebContentsImpl::ShouldIgnoreUnresponsiveRenderer`, and every page here has one: the top color's
  // captures). After a person's click or key press for the shown page its main frame is asked to answer ("dew.ping");
  // no answer within kUnresponsiveDelay and the page is reported stuck.
  int _pingID;                // the question waiting for its answer (0: none)
  NSUInteger _pingDeadline;   // bumped to call off the pending deadline
  BOOL _awaitingHangAnswer;   // reported stuck and the app hasn't answered (Wait / Reload) yet
  BOOL _toldUnresponsive;     // the delegate heard "stuck" and not "responsive" since
  int _mainRendererPID;       // the main frame's renderer, from its last answer ("dew.ping", "dew.content")
  std::string _mainRendererFrame;  // ...and the main frame it came from (`currentMainRendererPID`)
  BOOL _pingScheduled;        // a question goes out shortly, once the input has reached the page
  BOOL _inputSincePing;       // input came while a question was out: asked again once its answer is back
  CefRefPtr<CefUnresponsiveProcessCallback> _cefHangCallback;  // Chromium's own report, when it comes
  double _topEdgeMeasureMicros;    // of which the column measurement
  NSInteger _fillCorrections;
  BOOL _foreignWindow;  // lives in a Chrome-created (adopted) window, not our own CefWindow
  BOOL _foreignWindowKnown;
  BOOL _foreignWindowIsPopup;
  void (^_foreignWindowKnownBlock)(void);
  int _scriptsVersionAtCreate;
  int _scriptsSyncedVersion;
  std::unordered_set<std::string> _scriptsSyncedProcesses;
  int _drmWatchVersionAtCreate;
  BOOL _hasShownAtCreate;
  BOOL _shownChangedSinceCreate;
  BOOL _speculativePreload;
  BOOL _speculativePreloadEverSet;
  /// "Run this page without Dew"'s site (`runsWithoutDewSite`), and whether it was ever on (its frames are told then).
  NSString* _noDewSite;
  BOOL _noDewEverOn;
  NSSet<NSValue*>* _popupWindowsBefore;  // popup of a Chrome-created tab: windows that existed before its window
  double _popupAwaitSinceMs;
  BOOL _fillScheduled;
  BOOL _geometrySyncScheduled;
  NSMutableArray* _fillObservers;
  /// The find session's text and case (`find:`), until `stopFinding`.
  NSString* _findSession;
  BOOL _findSessionMatchCase;
  BOOL _closeRequestedByApp;
  // Patch 0054's login pop-up rule, narrowed: the opener site's grants before this pop-up opened, the
  // grants this pop-up created (embedded site → top-level site), and whether it went back to that top-level site after.
  NSSet<NSString*>* _loginPopupPriorGrants;
  NSMutableDictionary<NSString*, NSString*>* _loginPopupFreshGrants;
  BOOL _loginPopupReturned;
  BOOL _pendingClose;
  BOOL _pendingCloseForce;
  BOOL _ghostVisible;
  BOOL _wantsFocus;
  BOOL _hasFocus;
  NSRect _lastGhostFrame;
  NSInteger _reattachCount;
  NSInteger _reparentAttempts;
  double _createdAtMs;
  double _reparentedAtMs;
  NSMutableArray<void (^)(void)>* _afterCreate;
  std::map<int, PendingPopup> _pendingPopups;
  std::map<int, DevToolsCallback> _devToolsCallbacks;
  std::map<int, dispatch_source_t> _devToolsTimers;
  dispatch_source_t _loadEndRecaptureTimer;
  dispatch_source_t _canvasColorTimer;
  dispatch_source_t _topDirtyTimer;
  NSTimeInterval _loadEndAt;
  std::shared_ptr<RoutedDevToolsSessions> _routedSessions;
  NSMutableDictionary<NSString*, void (^)(NSData*)>* _routedSessionHandlers;
  int _nextDevToolsId;
  double _devToolsTimeout;
  BOOL _devToolsPersistent;
  NSUInteger _devToolsDetachGen;
  std::set<std::string> _editableFrames;
  /// Frames whose focus is a video, audio or a player holding one (`isMediaFocused`).
  std::set<std::string> _mediaFocusFrames;
  // Nested cross-origin subframe ancestor arming (patch 0056): (childFrameId, requestId) -> remaining ancestor frameIds.
  struct DewPendingAncestorArm {
    std::set<std::string> waiting;
    bool allArmed = true;
  };
  std::map<std::pair<std::string, int>, DewPendingAncestorArm> _pendingAncestorArms;
  NSUInteger _remoteAncestorArmAcks;  // completed remote ancestor arm relays (patch 0056 diagnostics)
  int _nextProcessQuery;
  std::map<int, ProcessQuery> _processQueries;
  // Each frame's renderer as it last answered a process query, by frame identifier. A frame keeps its identifier only
  // while it stays in one renderer (a navigation to another renderer makes a new frame), so its last answer stays true
  // for as long as the frame exists. Pruned to the page's frames at each query.
  std::map<std::string, int> _framePIDs;
  int _nextLangSampleQuery;
  std::map<int, void (^)(NSString* _Nullable)> _langSampleQueries;
  int _nextFieldScriptQuery;
  std::map<int, void (^)(void)> _fieldScriptQueries;
  struct PasswordQuery {
    std::string frameId;
    void (^completion)(NSString* _Nullable);
  };
  struct FieldTokenBinding {
    std::string frameId;
    std::string securityOrigin;
    std::string docStreamNonce;
    bool isMainFrame = false;
  };
  struct AutofillQuery {
    std::string frameId;
    void (^completion)(BOOL, BOOL, BOOL);
  };
  int _nextPasswordQuery;
  std::map<int, PasswordQuery> _passwordQueries;
  int _nextAutofillQuery;
  std::map<int, AutofillQuery> _autofillQueries;
  std::map<std::string, FieldTokenBinding> _passwordTokenFrames;  // password stream token -> frame/origin/nonce binding
  std::map<std::string, std::string> _passwordFrameTokens;        // CefFrame id -> active password stream token (1 per frame)
  std::map<std::string, FieldTokenBinding> _autofillTokenFrames;  // autofill stream token -> frame/origin/nonce binding
  std::map<std::string, std::string> _autofillFrameTokens;        // CefFrame id -> active autofill stream token (1 per frame)
  CefRefPtr<CefFrame> _pageWidthFitFrame;
  NSUInteger _pageWidthFitContentGeneration;
  int _pageWidthFitTicket;
  int _pageWidthFitQuery;
  BOOL _pageWidthFitTimedOut;
  dispatch_source_t _pageWidthFitTimeout;
  void (^_pageWidthFitReply)(DewPageWidthFitReading, int, int, int, double, BOOL);
  std::map<std::string, std::array<bool, 5>> _mediaFrames;  // frame id -> audible, hasVideo (PiP), inPiP, protected, playingVideo
  std::map<std::string, MediaSessionFrame> _mediaSessionFrames;
  uint64_t _mediaSessionStarts;
  std::string _mediaSessionFrame;  // the frame whose session is reported ("" for none)
  BOOL _mediaSessionPlaying, _mediaSessionCanGoNext, _mediaSessionCanGoPrevious, _mediaSessionHasVideo;
  NSString* _mediaSessionTitle;
  NSString* _mediaSessionArtist;
  NSString* _mediaSessionDocument;  // the reporting document's id: its buttons are for that document only
  BOOL _docPiP;
  DewStateFields _pendingFields;
  BOOL _flushScheduled;
  NSURL* _faviconURLFetched;
  NSURL* _pendingFaviconURL;
  NSUInteger _faviconFetchGen;
  uint64_t _findRequestId;
  NSInteger _pendingZoomSet;
  // State
  NSURL* _url;
  BOOL _keepsLoadedURL;  // made blank after a `loadURL:`: its first about:blank isn't the address
  NSURL* _pendingInitialURL;  // `loadURL:` called before `createWithURL:`: passed directly to avoid about:blank → LoadURL double nav
  void (^_deferredCreate)(void);  // deferred browser creation waiting for the first `loadURL:` after delegate attach
  NSSize _initialSize;  // preferred viewport size (points) before `_hostView` is attached to a pane
  NSSize _detachedSize;  // the page's size while `_hostView` is in no window (`setDetachedSize:`); zero: none
  BOOL _detachedSizeDue;  // `_hostView` left its window: the next geometry sync gives it `_detachedSize`
  BOOL _emptySpare;  // when YES and initial URL is nil, create with empty URL (chrome://ignore/) so no about:blank commits
  NSString* _title;
  NSURL* _titleURL;
  BOOL _isLoading;
  BOOL _countedAsLoading;
  BOOL _loadingCapGranted;
  double _progress;
  BOOL _canGoBack, _canGoForward;
  NSURL* _faviconURL;
  BOOL _isAudible, _isMuted, _isFullscreen;
  NSColor* _themeColor;
  NSColor* _pageTopColor;
  NSColor* _pageBackgroundColor;
  /// The canvas color the page last reported (`updateHostBackground`), and the document it came from.
  NSColor* _canvasColor;
  NSUInteger _canvasColorDocument;
  /// The color observer's id of the document whose reports are taken: the first one accepted since the main frame's
  /// load start (DEW_MSG_COLORS); nil until then.
  NSString* _colorDocument;
  double _zoomLevel;
  BOOL _isCrashed;
  BOOL _everShownInWindow;
  // Freed in place (patch 0009, -discard) and not loading again yet: no document, the history kept.
  BOOL _discarded;
  BOOL _chromeMadeFirstPage;  // a tab Chrome made, before its first page is decided (`isChromeMadeFirstPage`)
  BOOL _openedForChromeNewTabPage;  // a tab Chrome made on a New Tab page, about:blank since and going nowhere else
  // Freed because its renderer was evicted for memory (CEF 158's TS_EVICTED_FOR_MEMORY) while hidden: shown again, it
  // reloads its entry (the contents' renderer is gone, so a load-if-needed alone wouldn't).
  BOOL _evictedForMemory;
  BOOL _evictReloadAsked;  // that reload was asked since the page was last hidden: asked once per show
  int _popupsInPageHold;  // patch 0011's hold while popups are drawn in the page, 0 when none
  // Freed in place and no document committed since (its reload commits at the next main-frame load start, or fails):
  // what's on screen is the empty document content left there, so nothing is measured or taken from it.
  BOOL _awaitingDocument;
  BOOL _pageWidthFitVisible;
  NSInteger _errorCode;
  NSString* _errorDescription;
  NSURL* _failedURL;
  /// The main frame's document of the moment for the main-content signal: bumped at every main-frame commit, failure
  /// and renderer exit, so a renderer's reply about an earlier document (DEW_MSG_CONTENT) is dropped.
  NSUInteger _contentGeneration;
  NSDate* _mainContentLoadedAt;
  NSDate* _navigationPendingSince;
  NSURL* _pendingNavigationURL;
  /// The last main-frame navigation (or its last redirect) was sent with POST; kept after it ends, for its failure.
  BOOL _lastNavigationIsPost;
  BOOL _failedLoadWasPost;
  NSInteger _loadFailureCount;
  BOOL _hasVideo, _hasPlayingVideo, _isInPictureInPicture, _isSecure, _isEditableFocused, _isMediaFocused;
  NSTimeInterval _extensionLeaseTypedAt;  // `leaseExtensionsTyping:`
  NSTimeInterval _personInputAt;          // the last click or key into this page (`notePersonInput`)
  NSUInteger _scriptedFocusLeaseDocument;  // _documentGeneration + 1 once a focus without input leased (once a document)
  BOOL _hasProtectedVideo;
  NSMutableArray<DewPermissionRequest*>* _pendingPermissions;
  // The JS dialog the app is showing for this page, until answered (weak: dropping it unanswered cancels it).
  __weak DewJSDialogRequest* _pendingJSDialog;
  // Camera / microphone requests not answered yet (the person, or macOS after them): refused when the page closes.
  // CEF's callback holds the browser, which holds its request context — a private page's profile.
  NSHashTable<DewPromptRequest*>* _pendingMediaPrompts;
  NSArray<NSString*>* _lastContextMenu;
  void (^_devToolsEventHandler)(NSString*, NSString*);
  BOOL _autoResize;
  NSEdgeInsets _insets;  // web contents inset within the ghost window (Chrome-UI windows adopted from Chrome)
  NSEdgeInsets _firstInsets;  // as first measured (all 0 with patch 0019)
  CGFloat _maxInsetTop;       // the largest top inset seen (0 with patch 0019)
  BOOL _settingGhostFrame;  // syncGeometry is moving the ghost: not Chrome resizing its window
  BOOL _ghostMoveHeld;  // syncGeometry kept the ghost's place while its window's shell slides (`setGhostMovesHeld`)
  BOOL _ghostDetachScheduled;
  BOOL _chromeActivateScheduled;  // the ghost is ordered out after this pass's commit (`scheduleGhostDetach`)
  cef_color_t _appliedGhostBg;
  NSSize _lastSyncedHostSize;
  BOOL _dividerResizeActive;
  BOOL _dividerResizeInFlight;
  BOOL _dividerResizePending;
  int _dividerResizeSeq;
  NSTimeInterval _dividerResizeSentAt;
  NSTimeInterval _dividerResizeNextAllowed;
  dispatch_source_t _dividerResizeTimer;
  void (^_dividerResizeReady)(void);
  // A Chrome-created window as Chrome laid it out, before Dew sized it (`syncGeometry`): its content area when it was
  // claimed or Chrome resized it, and its web contents' size when first seen there. Zero until known.
  NSSize _chromeContentSize;
  NSSize _chromeWebContentsSize;
  // The contents size Chromium asked for (`contentsBoundsRequested:`), for an adopted pop-up's card.
  NSSize _requestedPopupSize;
  BOOL _ghostSizedByDew;
  BOOL _foreignInsetsMeasured;
  BOOL _followingForeignLayout;
  BOOL _foreignLayoutRecheck;  // a layout came while the ghost wasn't in step: look again after the next geometry sync
  double _foreignLayoutBurstStartMs;
  NSInteger _foreignLayoutBurst;
  NSInteger _foreignLayoutRateLimited;    // seconds that hit the limit
  BOOL _foreignLayoutDeferred;            // this second's look-again is scheduled
  NSMutableDictionary<NSString*, NSNumber*>* _chromeUIWindows;  // child windows in the hidden UI: kept / bubble / overlay
  NSInteger _foreignInsetUpdates;
  NSSize _autoResizeMin, _autoResizeMax;
  NSString* _contextAutoSelect;
  BOOL _contextAutoSelectArmed;
}

- (instancetype)initWithEngine:(DewEngineCore*)engine
                   profileKind:(DewProfileKind)kind
                     profileID:(NSString*)profileID
                requestContext:(CefRefPtr<CefRequestContext>)requestContext
                        active:(BOOL)active
                      internal:(BOOL)internal {
  if ((self = [super init])) {
    _engine = engine;
    _handleIdentifier = [engine nextHandleIdentifier];
    _profileKind = kind;
    _profileIdentifier = [profileID copy];
    _requestContext = requestContext;
    _active = active;
    _internal = internal;
    _title = @"";
    _afterCreate = [NSMutableArray array];
    _pendingPermissions = [NSMutableArray array];
    _pendingMediaPrompts = [NSHashTable weakObjectsHashTable];
    _client = new Client(self);
    _bvDelegate = new BrowserViewDelegate(self);
    [LiveBrowsers() addObject:self];
    const NSSize seedSize = (!internal && g_lastActiveHostSize.width >= 400 && g_lastActiveHostSize.height >= 300)
                                ? g_lastActiveHostSize
                                : NSMakeSize(800, 600);
    _hostView = [[DewHostView alloc] initWithFrame:NSMakeRect(0, 0, seedSize.width, seedSize.height)];
    _hostView.owner = self;
    _hostView.layer.backgroundColor = NSColor.whiteColor.CGColor;  // the page base (`dew::PageBaseColor`) until a page reports its canvas
    _hostView.autoresizesSubviews = YES;
    _container = [[DewPageContainerView alloc] initWithFrame:_hostView.bounds];
    _container.wantsLayer = YES;
    _container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _container.hidden = !active;
    [_hostView addSubview:_container];
    _createdAtMs = NowMs();
    _scriptsVersionAtCreate = -1;
    _scriptsSyncedVersion = -1;
    _drmWatchVersionAtCreate = -1;
    _devToolsTimeout = 20.0;
    _routedSessions = std::make_shared<RoutedDevToolsSessions>();
    _routedSessionHandlers = [NSMutableDictionary dictionary];
  }
  return self;
}

- (void)updateLoadingPumpCount {
  const BOOL want = !_closed && _active && _isLoading;
  if (!_isLoading) {
    _loadingCapGranted = NO;
  }
  if (want == _countedAsLoading) {
    return;
  }
  _countedAsLoading = want;
  if (want) {
    const int fresh = _loadingCapGranted ? 0 : 1;
    _loadingCapGranted = YES;
    DewPumpNoteBrowserLoadingDelta(1, fresh);
  } else {
    DewPumpNoteBrowserLoadingDelta(-1, 0);
  }
}

- (void)dealloc {
  if (_countedAsLoading) {
    _countedAsLoading = NO;
    DewPumpNoteBrowserLoadingDelta(-1, 0);
  }
  [self failLangSamples];
  [self failFieldScriptInstalls];
  [self failPasswordQueries];
  [self clearFieldTokenBindings];
  [self stopPageWidthFitObservation];
  if (_loadEndRecaptureTimer) {
    dispatch_source_cancel(_loadEndRecaptureTimer);
    _loadEndRecaptureTimer = nil;
  }
  if (_canvasColorTimer) {
    dispatch_source_cancel(_canvasColorTimer);
    _canvasColorTimer = nil;
  }
  if (_topDirtyTimer) {
    dispatch_source_cancel(_topDirtyTimer);
    _topDirtyTimer = nil;
  }
  if (_dividerResizeTimer) {
    dispatch_source_cancel(_dividerResizeTimer);
    _dividerResizeTimer = nil;
  }
  if (_dividerResizeActive) {
    _dividerResizeActive = NO;
    g_activeDividerResizes = MAX(0, g_activeDividerResizes - 1);
  }
  for (auto& it : _devToolsTimers) {
    dispatch_source_cancel(it.second);
  }
  _devToolsTimers.clear();
  Log("DewBrowser %ld dealloc", (long)_handleIdentifier);
}

// MARK: Accessors

- (NSView*)hostView {
  return _hostView;
}
- (NSInteger)cefIdentifier {
  return _cefBrowser ? _cefBrowser->GetIdentifier() : 0;
}
- (void)fedcmRoomWithdrawnForGood:(BOOL)forGood {
  if (_cefBrowser) {
    dew::FedCmRoomWithdrawn(_cefBrowser->GetIdentifier(), forGood);
  }
}
- (BOOL)isInternal {
  return _internal;
}
- (NSString*)requestContextPath {
  if (!_cefBrowser) {
    return nil;
  }
  CefRefPtr<CefRequestContext> context = _cefBrowser->GetHost()->GetRequestContext();
  return context ? ToNS(context->GetCachePath()) : nil;
}
- (CefRefPtr<Client>)client {
  return _client;
}
- (CefRefPtr<CefBrowser>)cefBrowser {
  return _cefBrowser;
}
- (CefRefPtr<BrowserViewDelegate>)browserViewDelegate {
  return _bvDelegate;
}
- (DewEngineCore*)engine {
  return _engine;
}

static cef_color_t CefColorFromSRGB(NSColor* color) {
  NSColor* srgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  if (!srgb) {
    return dew::PageBaseColor();
  }
  const uint8_t r = (uint8_t)llround(MAX(0.0, MIN(1.0, srgb.redComponent)) * 255.0);
  const uint8_t g = (uint8_t)llround(MAX(0.0, MIN(1.0, srgb.greenComponent)) * 255.0);
  const uint8_t b = (uint8_t)llround(MAX(0.0, MIN(1.0, srgb.blueComponent)) * 255.0);
  return CefColorSetARGB(255, r, g, b);
}

- (nullable NSColor*)sampledTrailingEdgeColor {
  if (!_topEdgeSampled || _topEdgeProvisional || !_topEdge || _topEdge.ends.length < 6 * sizeof(float)) {
    return nil;
  }
  const float* ends = (const float*)_topEdge.ends.bytes;
  const CGFloat r = MAX(0.0, MIN(1.0, (CGFloat)ends[3]));
  const CGFloat g = MAX(0.0, MIN(1.0, (CGFloat)ends[4]));
  const CGFloat b = MAX(0.0, MIN(1.0, (CGFloat)ends[5]));
  return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];
}

- (NSColor*)resolvedHostBackgroundColor {
  NSColor* base = [NSColor.whiteColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: NSColor.whiteColor;
  NSColor* canvas = [_canvasColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  if (canvas && canvas.alphaComponent >= 1) {
    // Dark SPAs with transparent html/body and no color-scheme: dark report the light default canvas (white) even
    // though the painted page edge is dark. When a fresh top-edge capture matches the current DOM signature, use the
    // painted trailing edge color so growing the card never flashes white.
    const BOOL lightDefault =
        _pageBackgroundDefault && canvas.redComponent > 0.95 && canvas.greenComponent > 0.95 && canvas.blueComponent > 0.95;
    if (lightDefault && _acceptedSignature.length > 0 && [_acceptedSignature isEqualToString:_topSignature ?: @""]) {
      if (NSColor* edge = [self sampledTrailingEdgeColor]) {
        return edge;
      }
    }
    return canvas;
  }
  if (NSColor* edge = [self sampledTrailingEdgeColor]) {
    return edge;
  }
  return base;
}

/// What shows behind Chromium's content where it hasn't drawn yet: a page made larger (the sidebar hiding, focus mode
/// on, divider grow) is resized at once, and any strip Chromium hasn't painted yet shows the host and compositor root
/// background. Both take the page's resolved canvas/edge color, never the white base on a dark page. A new document
/// keeps the last page's until it reports its own; one that reports none (about:blank, chrome://) falls back to the
/// default shortly after it has loaded (`onLoadEndMainFrame`).
- (void)updateHostBackground {
  NSColor* resolved = [self resolvedHostBackgroundColor];
  CGColorRef color = resolved.CGColor;
  CALayer* layer = _hostView.layer;
  if (layer && !(layer.backgroundColor && CGColorEqualToColor(layer.backgroundColor, color))) {
    layer.backgroundColor = color;  // a view's own layer: no implicit animation
  }
  const cef_color_t cefBg = CefColorFromSRGB(resolved);
  if (cefBg != _appliedGhostBg) {
    _appliedGhostBg = cefBg;
    if (_ghostWindow) {
      _ghostWindow->SetBackgroundColor(cefBg);
    }
    if (_browserView) {
      _browserView->SetBackgroundColor(cefBg);
    }
  }
}

/// CEF reset the ghost window's and browser view's backgrounds to the theme's (`GhostWindowDelegate::OnThemeChanged`):
/// set them to the page's again, past `updateHostBackground`'s check for an unchanged color.
- (void)themeResetHostBackground {
  _appliedGhostBg = 0;
  [self updateHostBackground];
}

// A stand-in reports the address it stands in for (`DewBlockedPages.h`), here and in the other addresses below.
- (NSURL*)url {
  return DewBlockedPageShownURL(_url);
}
- (NSString*)title {
  return DewBlockedPageShownTitle(_title);
}
- (NSURL*)titleURL {
  return DewBlockedPageShownURL(_titleURL);
}
- (BOOL)isLoading {
  return _isLoading;
}
- (double)progress {
  return _progress;
}
- (BOOL)canGoBack {
  return _canGoBack;
}
- (BOOL)canGoForward {
  return _canGoForward;
}
- (NSURL*)faviconURL {
  return _faviconURL;
}
- (BOOL)isAudible {
  return _isAudible;
}
- (BOOL)isMuted {
  return _isMuted;
}
- (BOOL)isFullscreen {
  return _isFullscreen;
}
- (NSColor*)themeColor {
  return _themeColor;
}
// The sampled top only: the order is sampled top → theme color → background (and the background is never
// an accent candidate), so the background is reported separately rather than standing in for the sample.
- (NSColor*)pageTopColor {
  return _pageTopColor;
}
- (DewTopEdge*)topEdge {
  return _topEdge;
}
- (BOOL)topEdgeSampled {
  return _topEdgeSampled;
}
- (NSURL*)documentURL {
  return DewBlockedPageShownURL(_documentURL);
}
- (NSURL*)focusedFrameURL {
  if (_closed || _discarded || !_cefBrowser) {
    return nil;
  }
  CefRefPtr<CefFrame> focused = _cefBrowser->GetFocusedFrame();
  if (!focused || !focused->IsValid()) {
    return nil;
  }
  return ToURL(focused->GetURL());
}
- (NSURL*)topEdgePageURL {
  return _topEdgePageURL;
}
- (NSUInteger)topEdgeSampleSerial {
  return _topEdgeSampleSerial;
}
- (NSColor*)topEdgeSampleTopColor {
  return _topEdgeSampleTopColor;
}
- (NSColor*)topEdgeSampleThemeColor {
  return _topEdgeSampleThemeColor;
}
- (NSColor*)topEdgeSampleBackgroundColor {
  return _topEdgeSampleBackgroundColor;
}
- (NSUInteger)scrollSettles {
  return _scrollSettles;
}

- (BOOL)pageScrolledFromTop {
  return _pageScrolledFromTop;
}
- (NSColor*)underBarColor {
  return _underBarColor;
}
- (BOOL)pageBackgroundIsDefault {
  return _pageBackgroundDefault;
}
- (BOOL)topEdgeIsProvisional {
  return _topEdgeProvisional;
}
- (BOOL)underBarShowsTop {
  return _underBarTop;
}
- (NSColor*)pageBackgroundColor {
  return _pageBackgroundColor;
}
- (double)zoomLevel {
  return _zoomLevel;
}
- (BOOL)isCrashed {
  return _isCrashed;
}
- (BOOL)isDiscarded {
  return _discarded;
}
- (NSInteger)errorCode {
  return _errorCode;
}
- (NSString*)errorDescription {
  return _errorDescription;
}
- (NSURL*)failedURL {
  return DewBlockedPageShownURL(_failedURL);
}
- (NSDate*)mainContentLoadedAt {
  return _mainContentLoadedAt;
}
- (NSDate*)navigationPendingSince {
  return _navigationPendingSince;
}
- (NSURL*)pendingNavigationURL {
  return _navigationPendingSince ? DewBlockedPageShownURL(_pendingNavigationURL) : nil;
}
- (BOOL)failedLoadWasPost {
  return _errorCode != 0 && _failedLoadWasPost;
}
- (NSInteger)loadFailureCount {
  return _loadFailureCount;
}
- (BOOL)hasVideo {
  return _hasVideo;
}
- (BOOL)hasProtectedVideo {
  return _hasProtectedVideo;
}
- (BOOL)isInPictureInPicture {
  return _isInPictureInPicture || _docPiP;
}
- (BOOL)hasPlayingVideo {
  return _hasPlayingVideo;
}
- (BOOL)hasMediaSession {
  return !_mediaSessionFrame.empty();
}
- (BOOL)mediaSessionPlaying {
  return _mediaSessionPlaying;
}
- (NSString*)mediaSessionTitle {
  return _mediaSessionTitle ?: @"";
}
- (NSString*)mediaSessionArtist {
  return _mediaSessionArtist ?: @"";
}
- (BOOL)mediaSessionCanGoNext {
  return _mediaSessionCanGoNext;
}
- (BOOL)mediaSessionCanGoPrevious {
  return _mediaSessionCanGoPrevious;
}
- (BOOL)mediaSessionHasVideo {
  return _mediaSessionHasVideo;
}
- (BOOL)isSecure {
  return _isSecure;
}
- (BOOL)isEditableFocused {
  return _isEditableFocused;
}
- (BOOL)isMediaFocused {
  return _isMediaFocused;
}
/// `isEditableFocused` / `isMediaFocused` from the frames that said so; told with `DewStateFieldFocus` when either changes.
- (void)refreshFocusState {
  BOOL editable = !_editableFrames.empty();
  BOOL media = !_mediaFocusFrames.empty();
  if (editable != _isEditableFocused || media != _isMediaFocused) {
    _isEditableFocused = editable;
    _isMediaFocused = media;
    [self notify:DewStateFieldFocus];
  }
}
- (BOOL)isVisible {
  return _active;
}
- (BOOL)isActive {
  return _current;
}
- (BOOL)ignoresMouseMoves {
  return _ignoresMouseMoves;
}
- (BOOL)isCapturingCamera {
  return _capCamera;
}
- (BOOL)isCapturingMicrophone {
  return _capMic;
}
- (BOOL)isCapturingScreen {
  return _capScreen;
}
- (uint64_t)screenShareID {
  return _screenShares.lastObject[0].unsignedLongLongValue;
}
- (NSInteger)screenShareKind {
  return _screenShares.lastObject[1].integerValue;
}
- (NSInteger)screenShareBrowser {
  return _screenShares.lastObject[2].integerValue;
}
- (BOOL)screenShareCanSwitch {
  return _screenShares.lastObject[3].boolValue;
}

- (void)onScreenShare:(uint64_t)share
                 kind:(int)kind
        sharedBrowser:(int)shared
            canSwitch:(BOOL)canSwitch
              running:(BOOL)running {
  if (!_screenShares) {
    _screenShares = [NSMutableArray array];
  }
  NSUInteger index = [_screenShares indexOfObjectPassingTest:^BOOL(NSArray<NSNumber*>* entry, NSUInteger, BOOL*) {
    return entry[0].unsignedLongLongValue == share;
  }];
  if (running) {
    NSArray<NSNumber*>* entry = @[ @(share), @(kind), @(shared), @(canSwitch) ];
    if (index == NSNotFound) {
      [_screenShares addObject:entry];
    } else {
      _screenShares[index] = entry;
    }
  } else if (index != NSNotFound) {
    [_screenShares removeObjectAtIndex:index];
  } else {
    return;
  }
  [self notify:DewStateFieldCapture];
}

- (void)stopScreenShare {
  for (NSArray<NSNumber*>* entry in [_screenShares copy]) {
    dew::DisplayCaptureStop(entry[0].unsignedLongLongValue);
  }
}

- (BOOL)shareInsteadBrowser:(NSInteger)identifier {
  NSArray<NSNumber*>* entry = _screenShares.lastObject;
  if (!entry || !entry[3].boolValue || identifier <= 0 || identifier == entry[2].integerValue) {
    return NO;
  }
  return dew::DisplayCaptureSwitch(entry[0].unsignedLongLongValue, (int)identifier);
}
- (NSString*)contentMIMEType {
  return _contentMIMEType;
}
- (NSSize)autoSize {
  return _autoSize;
}
- (BOOL)isClosed {
  return _closed;
}

// MARK: Creation

- (CefRect)initialGhostBounds {
  auto validSize = [](NSSize s) {
    return std::isfinite(s.width) && std::isfinite(s.height) && s.width >= 50 && s.height >= 50;
  };
  NSSize size = _hostView.window ? _hostView.bounds.size : _initialSize;
  if (!validSize(size)) {
    size = _hostView.bounds.size;
  }
  if (!validSize(size)) {
    NSRect screen = NSScreen.mainScreen.visibleFrame;
    const CGFloat sw = (std::isfinite(screen.size.width) && screen.size.width >= 50) ? screen.size.width : 1280;
    const CGFloat sh = (std::isfinite(screen.size.height) && screen.size.height >= 50) ? screen.size.height : 800;
    size = NSMakeSize(MIN(1280, sw), MIN(800, sh));
  }
  const double w = std::clamp<double>(size.width, 50.0, 16384.0);
  const double h = std::clamp<double>(size.height, 50.0, 16384.0);
  // If already attached to a host window, convert to Views top-left screen coordinates directly so Chromium creates
  // the ghost at its final screen rect without an extra move + RenderWidgetHostView bounds IPC.
  NSWindow* host = _hostView.window;
  if (host && validSize(_hostView.bounds.size)) {
    NSRect inWin = [_hostView convertRect:_hostView.bounds toView:nil];
    NSRect inScreen = [host convertRectToScreen:inWin];
    if (dew::GhostFrameIsPlaceable(inScreen)) {
      NSScreen* primary = NSScreen.screens.firstObject ?: NSScreen.mainScreen;
      const CGFloat primaryH = primary ? primary.frame.size.height : 0;
      if (primaryH > 0) {
        return CefRect((int)llround(inScreen.origin.x), (int)llround(primaryH - NSMaxY(inScreen)),
                       (int)llround(w), (int)llround(h));
      }
    }
  }
  // Views uses top-left screen coordinates; the ghost is never visible before being attached anyway.
  return CefRect(0, 0, (int)llround(w), (int)llround(h));
}

- (CefBrowserSettings)browserSettings {
  CefBrowserSettings settings;
  settings.background_color = dew::PageBaseColor();
  if (!getenv("DEW_ENGINE_PLAIN_SETTINGS")) {
    settings.chrome_status_bubble = STATE_DISABLED;
    settings.chrome_zoom_bubble = STATE_DISABLED;
  }
  return settings;
}

// Read as Chromium reads the address: whitespace trimmed, view-source: off, any case and escapes.
static bool ParsedAddress(NSURL* url, NSString** scheme, NSString** host, NSString** path) {
  NSString* address = [url.absoluteString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  while ([address.lowercaseString hasPrefix:@"view-source:"]) {
    address = [address substringFromIndex:12];
  }
  CefURLParts parts;
  if (!address.length || !CefParseURL(ToStd(address), parts)) {
    return false;
  }
  *scheme = ToNS(CefString(&parts.scheme)).lowercaseString ?: @"";
  *host = ToNS(CefString(&parts.host)).lowercaseString ?: @"";
  *path = ToNS(CefString(&parts.path)) ?: @"";
  return true;
}

namespace dew {

NSURL* BlockedPageStandIn(NSURL* url) {
  NSString *scheme, *host, *path;
  if (!url || !ParsedAddress(url, &scheme, &host, &path) || !DewBlockedPageNeedsStandIn(scheme, host, path)) {
    return nil;
  }
  return [NSURL URLWithString:DewBlockedPageStandInAddress(url.absoluteString)];
}

bool IsEngineNewTabPage(NSURL* url) {
  NSString *scheme, *host, *path;
  return url && ParsedAddress(url, &scheme, &host, &path) && DewIsEngineNewTabPage(scheme, host);
}

}  // namespace dew

// Dew's own loads open an address's stand-in in its place (`DewBlockedPages.h`); anything else as it is.
static NSURL* WithStandIn(NSURL* url) {
  NSURL* standIn = BlockedPageStandIn(url);
  if (!standIn) {
    return url;
  }
  Log("blocked page: %s opened as its stand-in", ToStd(url.absoluteString).c_str());
  return standIn;
}

- (void)setDeferredCreate:(void (^)(void))create {
  _deferredCreate = [create copy];
}

- (void)setInitialSize:(NSSize)size {
  _initialSize = size;
  if (!_hostView.window && size.width >= 50 && size.height >= 50) {
    _hostView.frame = NSMakeRect(0, 0, size.width, size.height);
  }
}

- (void)setDetachedSize:(NSSize)size {
  const BOOL valid = std::isfinite(size.width) && std::isfinite(size.height) && size.width >= 50 && size.height >= 50;
  _detachedSize = valid ? size : NSZeroSize;
  if (valid && !_hostView.window) {
    [self scheduleDetachedSize];
  }
}

// After the pass that took the view out of its window (with the geometry sync): a page moved straight to another pane,
// out of one window and into one in the same pass, never takes it.
- (void)scheduleDetachedSize {
  _detachedSizeDue = YES;
  [self scheduleGeometrySync];
}

- (void)applyDetachedSizeIfDue {
  if (!_detachedSizeDue) {
    return;
  }
  _detachedSizeDue = NO;
  if (_closed || _hostView.window || _autoResize || _detachedSize.width <= 0) {
    return;
  }
  _initialSize = _detachedSize;  // the ghost, if it's made later, starts at it too (`initialGhostBounds`)
  if (!NSEqualSizes(_hostView.frame.size, _detachedSize)) {
    [_hostView setFrameSize:_detachedSize];
  }
}

- (void)setEmptySpare:(BOOL)emptySpare {
  _emptySpare = emptySpare;
}

- (BOOL)speculativePreload {
  return _speculativePreload;
}

- (void)setSpeculativePreload:(BOOL)speculativePreload {
  if (_speculativePreload == speculativePreload && _speculativePreloadEverSet) {
    return;
  }
  _speculativePreload = speculativePreload;
  _speculativePreloadEverSet = YES;
  [self sendSpeculativePreloadStateToFrame:nullptr];
}

// MARK: Developer mode

/// The pages running without Dew now, by CEF browser id (`NoDewSitesSwitchValue`), main thread.
static std::map<int, std::string> g_noDewSites;

std::string dew::NoDewSitesSwitchValue() {
  std::string out;
  for (const auto& [id, site] : g_noDewSites) {
    out += (out.empty() ? "" : ";") + std::to_string(id) + ":" + site;
  }
  return out;
}
static NSString* (^g_siteOfHost)(NSString*) = nil;

+ (NSString* (^)(NSString*))siteOfHost {
  return g_siteOfHost;
}

+ (void)setSiteOfHost:(NSString* (^)(NSString*))block {
  g_siteOfHost = [block copy];
}

/// `url`'s site: the app's registrable domain of its host, else the host; nil without one.
static NSString* DewSiteOfURL(NSURL* url) {
  NSString* host = url.host.lowercaseString;
  if (host.length == 0) {
    return nil;
  }
  return g_siteOfHost ? g_siteOfHost(host) : host;
}

- (NSString*)runsWithoutDewSite {
  return _noDewSite;
}

- (void)setRunsWithoutDewSite:(NSString*)site {
  NSString* wanted = site.length ? site.lowercaseString : nil;
  if ((wanted == nil && _noDewSite == nil) || [wanted isEqualToString:_noDewSite]) {
    return;
  }
  _noDewSite = [wanted copy];
  _noDewEverOn = _noDewEverOn || wanted != nil;
  [self noteNoDewSiteEverywhere];
  [self notify:DewStateFieldDeveloper];
  dew::Log("browser %ld: page scripts %s", (long)self.handleIdentifier, wanted ? "off for its site (developer mode)" : "back on");
  // Its documents of now were set up as they were: the page loads again, every frame's new document as now told.
  [self reloadIgnoringCache:NO];
}

/// The site of now everywhere a document of this page may start: the launch switch of renderers started from now on,
/// and every renderer of now, through every page's frames (a renderer this page's next frame may go to can be one
/// another page's frames are in). Renderers keep it per page, beyond the page's objects there.
- (void)noteNoDewSiteEverywhere {
  const int id = _cefBrowser ? _cefBrowser->GetIdentifier() : 0;
  if (id) {
    // A private page's site never goes on a renderer's command line (visible in `ps`, kept in crash keys): its frames
    // still get it by message, at their creation and attach.
    if (_noDewSite && !dew::IsOffTheRecord(self, _cefBrowser)) {
      g_noDewSites[id] = _noDewSite.UTF8String;
    } else {
      g_noDewSites.erase(id);
    }
  }
  for (DewBrowser* b in [_engine allBrowsers]) {
    [b sendNoDewSite:_noDewSite ofBrowser:id];
  }
}

/// `site` (nil: off) for page `browserID`, to every frame of this page.
- (void)sendNoDewSite:(NSString*)site ofBrowser:(int)browserID {
  if (!_cefBrowser || _closed || !browserID) {
    return;
  }
  std::vector<CefString> ids;
  _cefBrowser->GetFrameIdentifiers(ids);
  for (const auto& fid : ids) {
    CefRefPtr<CefFrame> f = _cefBrowser->GetFrameByIdentifier(fid);
    if (!f || !f->IsValid()) {
      continue;
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_NO_DEW);
    msg->GetArgumentList()->SetString(0, site ? std::string(site.UTF8String) : std::string());
    msg->GetArgumentList()->SetInt(1, browserID);
    f->SendProcessMessage(PID_RENDERER, msg);
  }
}

- (void)sendRunsWithoutDewToFrame:(CefRefPtr<CefFrame>)frame {
  if (!_noDewEverOn || !_cefBrowser || _closed) {
    return;
  }
  const std::string site = _noDewSite ? std::string(_noDewSite.UTF8String) : std::string();
  const int browserID = _cefBrowser->GetIdentifier();
  auto send = [&](CefRefPtr<CefFrame> f) {
    if (!f || !f->IsValid()) {
      return;
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_NO_DEW);
    msg->GetArgumentList()->SetString(0, site);
    msg->GetArgumentList()->SetInt(1, browserID);
    f->SendProcessMessage(PID_RENDERER, msg);
  };
  if (frame) {
    send(frame);
    return;
  }
  std::vector<CefString> ids;
  _cefBrowser->GetFrameIdentifiers(ids);
  for (const auto& fid : ids) {
    send(_cefBrowser->GetFrameByIdentifier(fid));
  }
}

- (void)mainDocumentCommittedForNoDew:(NSURL*)url {
  if (!_noDewSite) {
    return;
  }
  NSString* site = DewSiteOfURL(url);
  if (site && [site isEqualToString:_noDewSite]) {
    return;
  }
  // Another site's document committed (not a navigation that started: a mailto: link, a download or a 204 commits
  // nothing, and the visit goes on). Its documents were set up with Dew already: the renderer helper checks each
  // document's top-level site, so this ends what the page shows and tells every renderer.
  _noDewSite = nil;
  [self noteNoDewSiteEverywhere];
  [self notify:DewStateFieldDeveloper];
  dew::Log("browser %ld: page scripts back on (left the site)", (long)self.handleIdentifier);
}

- (BOOL)needsSpeculativePreloadSync {
  return _speculativePreloadEverSet;
}

- (void)sendSpeculativePreloadStateToFrame:(CefRefPtr<CefFrame>)frame {
  if (!_cefBrowser || _closed) {
    return;
  }
  auto send = [&](CefRefPtr<CefFrame> f) {
    if (!f || !f->IsValid()) {
      return;
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_SPECULATIVE_PRELOAD);
    msg->GetArgumentList()->SetBool(0, _speculativePreload);
    f->SendProcessMessage(PID_RENDERER, msg);
  };
  if (frame) {
    send(frame);
    return;
  }
  std::vector<CefString> ids;
  _cefBrowser->GetFrameIdentifiers(ids);
  for (const auto& fid : ids) {
    send(_cefBrowser->GetFrameByIdentifier(fid));
  }
}

- (void)createWithURL:(NSURL*)url extraInfo:(CefRefPtr<CefDictionaryValue>)extraInfo {
  _deferredCreate = nil;
  if (extraInfo && extraInfo->HasKey("shown")) {
    _hasShownAtCreate = YES;
  }
  if (_active) {
    DewPumpNoteFastLoadBurst();  // a visible browser is created: fast burst + busy bound (DewPumpBound.h)
  }
  if (_pendingInitialURL) {
    url = _pendingInitialURL;  // already WithStandIn'd by loadURL:; supersedes initial URL
    _pendingInitialURL = nil;
  } else {
    url = url ? WithStandIn(url) : nil;
  }
  std::string u = (_emptySpare && !url) ? std::string() : (url ? ToStd(url.absoluteString) : std::string("about:blank"));
  if (url) {
    _url = url;
  } else if (_url) {
    _keepsLoadedURL = YES;  // made blank: keeps the address a `loadURL:` before it set (a browser made after the commit)
  }
  _browserView = CefBrowserView::CreateBrowserView(_client, u, [self browserSettings], extraInfo, _requestContext,
                                                   _bvDelegate);
  CefWindow::CreateTopLevelWindow(new GhostWindowDelegate(self, _browserView, [self initialGhostBounds]));
  if (!_cefBrowser && _browserView) {
    if (CefRefPtr<CefBrowser> b = _browserView->GetBrowser()) {
      [self onAfterCreated:b];
    }
  }
}

- (void)adoptPopupBrowserView:(CefRefPtr<CefBrowserView>)browserView {
  _browserView = browserView;
  CefWindow::CreateTopLevelWindow(new GhostWindowDelegate(self, _browserView, [self initialGhostBounds]));
  if (!_cefBrowser) {
    if (CefRefPtr<CefBrowser> b = _browserView->GetBrowser()) {
      [self onAfterCreated:b];
    }
  }
  DewBrowser* opener = self.opener;
  __weak DewBrowser* weakSelf = self;
  // Deferred attach: hand control back to Chromium before the app mutates its model.
  dispatch_async(dispatch_get_main_queue(), ^{
    DewBrowser* child = weakSelf;
    if (child && !child.isClosed) {
      [opener popupChildReady:child];
    }
  });
}

- (void)adoptForeignBrowser:(CefRefPtr<CefBrowser>)browser {
  // Chrome created this browser in its own (Chrome UI) window. Reparent that window's content like a ghost. The
  // window usually doesn't exist yet: claim it when Chrome first shows it (window hooks, see IsOrClaimGhost), with a
  // polling fallback.
  _cefBrowser = browser;
  _chromeMadeFirstPage = YES;
  [self beginForeignWindowAdoption];
  if (_devToolsEventHandler || _devToolsPersistent || !_routedSessions->Empty()) {
    [self registerDevToolsObserver];
  }
  [self runAfterCreate];
}

- (BOOL)isChromeMadeFirstPage {
  return _chromeMadeFirstPage;
}

- (void)replaceChromeMadePage {
  CefRefPtr<CefBrowser> b = _cefBrowser;
  if (!b) {
    return;
  }
  NSURL* url = nil;
  if (CefRefPtr<CefNavigationEntry> e = b->GetHost()->GetVisibleNavigationEntry()) {
    url = e->IsValid() ? ToURL(e->GetURL()) : nil;
  }
  if (!url && b->GetMainFrame()) {
    url = ToURL(b->GetMainFrame()->GetURL());
  }
  if (!url.absoluteString.length) {
    return;  // no first page yet: its first navigation decides (`OnBeforeBrowse`)
  }
  _chromeMadeFirstPage = NO;
  if (IsEngineNewTabPage(url)) {
    [self openBlankForChromeNewTabPage];
  } else if (BlockedPageStandIn(url)) {
    [self loadURL:url];
  }
}

- (void)openBlankForChromeNewTabPage {
  Log("Chrome-made tab %ld on a New Tab page: opens about:blank", (long)self.handleIdentifier);
  _openedForChromeNewTabPage = YES;
  [self loadURL:[NSURL URLWithString:@"about:blank"]];
}

- (BOOL)openedForChromeNewTabPage {
  return _openedForChromeNewTabPage;
}

- (nullable NSString*)extensionOpenerByClick:(nullable BOOL*)byClick tagged:(nullable BOOL*)tagged {
  using OpenedTab = bool (*)(int browser_id, char* out, size_t out_size, bool* user_gesture);
  static OpenedTab openedTab = reinterpret_cast<OpenedTab>(dew::EngineExport("extension_opened_tab_v1"));
  CefRefPtr<CefBrowser> cb = self.cefBrowser;
  char identifier[64] = {0};
  bool gesture = false;
  if (openedTab && cb && openedTab(cb->GetIdentifier(), identifier, sizeof identifier, &gesture)) {
    if (byClick) {
      *byClick = gesture;
    }
    if (tagged) {
      *tagged = YES;
    }
    return @(identifier);
  }
  if (byClick) {
    *byClick = NO;
  }
  if (tagged) {
    *tagged = NO;
  }
  return self.importInstallOwner;
}

- (BOOL)hasForeignWindow {
  return _foreignWindow;
}

- (BOOL)foreignWindowIsPopup {
  return _foreignWindowIsPopup;
}

- (void)whenForeignWindowKnown:(void (^)(void))block {
  if (_foreignWindowKnown) {
    block();
  } else {
    _foreignWindowKnownBlock = [block copy];
  }
}

- (void)foreignWindowBecameKnown {
  _foreignWindowKnown = YES;
  void (^block)(void) = _foreignWindowKnownBlock;
  _foreignWindowKnownBlock = nil;
  if (block) {
    block();
  }
}

- (void)contentsBoundsRequested:(NSSize)size {
  if (_closed || !_foreignWindow) {
    return;
  }
  _requestedPopupSize = size;
  if (!_foreignWindowKnown || !_foreignWindowIsPopup) {
    return;  // a Chromium-made tab keeps its pane; a pop-up not yet known takes it at adoption (`adoptForeignWindow:`)
  }
  // As a frame Chromium set (`foreignWindowSetFrame:`): the card resizes, then the window is put back over it.
  BOOL resized = [self reportForeignPopupSize:size];
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (resized ? 400 : 0) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [weakSelf syncGeometry];
  });
}

// An extension's popup window: the size it asked to be shown at, as `autoSize` (the app's `preferredContentSize`).
// YES when that's a new size (the app was told).
- (BOOL)reportForeignPopupSize:(NSSize)size {
  size = NSMakeSize(round(size.width), round(size.height));
  if (size.width < 1 || size.height < 1) {
    return NO;
  }
  if (NSEqualSizes(size, _autoSize)) {
    return NO;
  }
  Log("browser %ld: extension popup window asks for %.0fx%.0f", (long)_handleIdentifier, size.width, size.height);
  _autoSize = size;
  [self notify:DewStateFieldPreferredSize];
  return YES;
}

// Chromium set its window's frame (the hook above): once the popup is in Dew, that's the extension resizing (or moving)
// it. A new size goes to the app, whose card then resizes, and the host view's resize puts the window back over it at
// that size: put back now, Chrome would see new → old → new (a relayout, and `windows.onBoundsChanged` with the old
// size an extension might answer). In case the card doesn't change (already at its limit), it's put back a little later
// anyway, a no-op once the card's resize has done it. A move or the same size: put back now.
- (void)foreignWindowSetFrame:(NSRect)frame {
  if (_closed || !_foreignWindow || _settingGhostFrame || !_ghostNSWindow) {
    return;
  }
  if (_reparentedAtMs == 0) {
    // Still Chrome's window: its content area as Chrome lays it out (adoption's fallback before the web contents show).
    if (!_ghostSizedByDew) {
      _chromeContentSize = [_ghostNSWindow contentRectForFrameRect:frame].size;
    }
    return;
  }
  if (!_foreignWindowIsPopup) {
    return;
  }
  NSSize content = [_ghostNSWindow contentRectForFrameRect:frame].size;
  BOOL resized = [self reportForeignPopupSize:NSMakeSize(content.width - _insets.left - _insets.right,
                                                         content.height - _insets.top - _insets.bottom)];
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (resized ? 400 : 0) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [weakSelf syncGeometry];
  });
}

- (void)beginForeignWindowAdoption {
  _foreignWindow = YES;
  if (!getenv("DEW_ENGINE_NO_EARLY_ADOPT")) {  // kill switch: adopt only by polling (window shown by Chrome first)
    if (Class widgetWindow = NSClassFromString(@"NativeWidgetMacNSWindow")) {
      InstallGhostWindowHooks(widgetWindow);
    }
    [PendingForeignAdoptions() addObject:self];
  }
  __weak DewBrowser* weakSelf = self;
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
    DewBrowser* s = weakSelf;
    if (s && !s->_closed && !s->_closeRequestedByApp && !s->_ghostNSWindow) {
      [s adoptForeignWindowAttempt:0];
    }
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (BOOL)isViewsHosted {
  return _browserView != nullptr;
}

- (BOOL)claimForeignWindow:(NSWindow*)w {
  if (_closed || !_cefBrowser || _ghostNSWindow) {
    [PendingForeignAdoptions() removeObject:self];
    return NO;
  }
  NSView* handle = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(_cefBrowser->GetHost()->GetWindowHandle());
  if (handle.window != w) {
    // A popup's Chrome window is created and shown before its WebContents is inserted (CEF AddNewContents), so it
    // can't be matched by the browser's view yet: take the first new, empty, top-level Chromium widget window.
    if (!_popupWindowsBefore || [_popupWindowsBefore containsObject:[NSValue valueWithNonretainedObject:w]] ||
        w.parentWindow || w.isVisible || ![NSStringFromClass(w.class) containsString:@"NativeWidget"] ||
        FindSubviewOfClass(w.contentView, @"WebContentsViewCocoa", 0) || NowMs() - _popupAwaitSinceMs > 3000) {
      return NO;
    }
  }
  _popupWindowsBefore = nil;
  // Called from inside Chromium's show / activate: make it a ghost now (never key, transparent, ignores the mouse),
  // reparent on the next turn, once Chromium has finished showing (and laying out) the window.
  [PendingForeignAdoptions() removeObject:self];
  [self configureGhostNSWindow:w];
  _chromeContentSize = [w contentRectForFrameRect:w.frame].size;  // Chrome's bounds: it's being shown at them
  Log("adoptForeignBrowser: window=%s claimed when Chrome showed it (visible=%d key=%d)", NSStringFromClass(w.class).UTF8String,
      w.isVisible, w.isKeyWindow);
  __weak DewBrowser* weakSelf = self;
  void (^adopt)(void) = ^{
    DewBrowser* s = weakSelf;
    if (s && !s->_closed && s->_ghostNSWindow == w) {
      [s adoptForeignWindow:w how:@"reparenting the claimed window"];
    }
  };
  // Self-test knob: a main thread busy with Chromium's work for this long after the show (a reported case: 65 ms),
  // so the page's own reparenting (commit, renderer ready) comes first.
  if (const char* delay = getenv("DEW_ENGINE_TEST_ADOPT_DELAY_MS")) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)atoi(delay) * NSEC_PER_MSEC), dispatch_get_main_queue(), adopt);
  } else {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, adopt);
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }
  return YES;
}

// At OnAfterCreated the browser's view is usually not in its Chrome window yet: retry until it is (≤ 5 s).
- (void)adoptForeignWindowAttempt:(int)attempt {
  if (_closed || !_cefBrowser || _ghostNSWindow) {
    return;
  }
  NSView* handle = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(_cefBrowser->GetHost()->GetWindowHandle());
  NSWindow* w = handle.window;
  if (!w) {
    if (attempt < 250) {
      const int64_t delayMs = attempt < 4 ? 1 : (attempt < 10 ? 2 : (attempt < 18 ? 5 : 20));
      __weak DewBrowser* weakSelf = self;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [weakSelf adoptForeignWindowAttempt:attempt + 1];
      });
    } else {
      [PendingForeignAdoptions() removeObject:self];
      Log("adoptForeignBrowser: no window after %d attempts", attempt);
      [self foreignWindowBecameKnown];
    }
    return;
  }
  [self adoptForeignWindow:w how:[NSString stringWithFormat:@"found after %d attempts", attempt]];
}

- (void)adoptForeignWindow:(NSWindow*)w how:(NSString*)how {
  [PendingForeignAdoptions() removeObject:self];
  // CEF says the same for every Chrome-created browser (IsPopup, GetOpenerIdentifier). Chrome's window tells: tabs and
  // normal windows are BrowserNativeWidgetWindow (immersive full screen), popups the plain widget. A new name in Chromium
  // reads as "not a popup": self-test chrometabs and E2E ui/mini-window catch it.
  _foreignWindowIsPopup = [NSStringFromClass(w.class) isEqualToString:@"NativeWidgetMacNSWindow"];
  Log("adoptForeignBrowser: window=%s %s: visible=%d alpha=%.2f key=%d", NSStringFromClass(w.class).UTF8String,
      how.UTF8String, w.isVisible, w.alphaValue, w.isKeyWindow);
  {
    NSView* wcv = FindSubviewOfClass(w.contentView, @"WebContentsViewCocoa", 0);
    if (wcv) {
      [self measureForeignInsets:w webContents:wcv];
    }
    if (wcv && !_ghostSizedByDew && _chromeWebContentsSize.width < 1 && wcv.bounds.size.width >= 1 &&
        wcv.bounds.size.height >= 1) {
      _chromeWebContentsSize = wcv.bounds.size;
    }
    if (!_ghostSizedByDew && _chromeContentSize.width < 1) {
      _chromeContentSize = [w contentRectForFrameRect:w.frame].size;
    }
    if (_foreignWindowIsPopup) {
      // The size Chrome laid the popup out at is the one the extension asked for (`chrome.windows.create` width / height,
      // less Chrome's title bar): the app's popup card takes it. Only Chrome's own layout counts: the web contents may
      // already be in Dew, the window sized to Dew's placeholder host view (800 × 600) by then (Chrome inserted them
      // right after showing the window and `tryReparent` ran before this). Their size as first seen in Chrome's window
      // tells exactly; else the window's content area as Chrome showed it, corrected once they're seen.
      // A size Chromium asked for since (FedCM's 500 pt pop-up, `contentsBoundsRequested:`) wins over that first layout.
      if (_requestedPopupSize.width >= 1) {
        [self reportForeignPopupSize:_requestedPopupSize];
      } else if (_chromeWebContentsSize.width >= 1) {
        [self reportForeignPopupSize:_chromeWebContentsSize];
      } else if (_chromeContentSize.width >= 1) {
        [self reportForeignPopupSize:_chromeContentSize];
      }
    }
    if (_ghostNSWindow != w) {
      [self configureGhostNSWindow:w];
    }
    if (_foreignWindowIsPopup) {
      [self tryReparent];
      [self updateGhostVisibility];
    } else {
      // For regular foreign tabs, deliver to the app first so `_hostView` attaches at the real pane frame before
      // `tryReparent` moves the compositor/WebContents views — avoiding a duplicate resize + Viz surface sync.
      [self foreignWindowBecameKnown];
      if (_closed || _closeRequestedByApp) {
        return;
      }
      [self tryReparent];
      [self updateGhostVisibility];
      return;
    }
  }
  [self foreignWindowBecameKnown];
}

// Where Chrome put the web contents in its window, while they are still there: the tab strip / toolbar / location bar
// above them (and anything around them) are kept out of the host view by these insets. Measured when the window is
// adopted, or by tryReparent just before it moves the web contents out if that comes first: the page can commit (or its
// renderer report ready) between Chrome showing the window and the adoption's next turn, and on a busy main thread
// that reparenting can win, leaving the insets at 0 and Chrome's UI in the page area for good (seen in 0.0.41).
- (void)measureForeignInsets:(NSWindow*)w webContents:(NSView*)wcv {
  NSRect content = [w.contentView convertRect:w.contentView.bounds toView:nil];
  NSRect web = [wcv convertRect:wcv.bounds toView:nil];
  _insets = NSEdgeInsetsMake(MAX(0, NSMaxY(content) - NSMaxY(web)), MAX(0, NSMinX(web) - NSMinX(content)),
                             MAX(0, NSMinY(web) - NSMinY(content)), MAX(0, NSMaxX(content) - NSMaxX(web)));
  if (!_foreignInsetsMeasured) {
    _firstInsets = _insets;
  }
  _maxInsetTop = MAX(_maxInsetTop, _insets.top);
  _foreignInsetsMeasured = YES;
  Log("adoptForeignBrowser: web contents insets t=%.0f l=%.0f b=%.0f r=%.0f", _insets.top, _insets.left, _insets.bottom,
      _insets.right);
}

// Chromium keeps laying out the adopted window: it places the reparented web contents where its layout puts them in
// the window's content view, which the container mirrors whenever the ghost's size is in step with it. So the web
// contents' frame there says how much of Chrome's UI is above and below them now (an infobar, a bookmarks bar, full
// screen hiding the toolbar, a first measurement taken too late): the top and bottom insets follow it and the ghost is
// resized, so only the web contents show in the host view. Not the sides: Chrome gives an extension's side panel the
// whole width it gets (measured: widening the ghost by the panel's width left the page 360 pt wide each time, the
// panel growing without end), so a side panel stays in the page area, as before.
- (void)followForeignLayout {
  if (!_foreignWindow || _closed || !_ghostNSWindow || !_webContentsView || _webContentsView.superview != _container ||
      _followingForeignLayout || ChromeUITrackingDisabled()) {
    return;
  }
  // Chromium lays the web contents out in the window's content view (its frame flipped against that height); the
  // container mirrors it up to the ghost's whole-point rounding (syncGeometry: NSIntegralRect, so a host view at
  // x = 250.5 makes the ghost 1 pt wider). More than that apart, a resize is under way: the ghost catches up at the end
  // of the pass, and Chromium lays out again.
  const NSSize cs = _container.bounds.size;
  const NSSize content = _ghostNSWindow.contentView.bounds.size;
  const NSSize host = _hostView.bounds.size;
  if (fabs(cs.width - content.width) > 1.5 || fabs(cs.height - content.height) > 1.5 || host.width < 1 || host.height < 1) {
    _foreignLayoutRecheck = YES;  // looked at again once the ghost is in step (end of syncGeometry)
    return;
  }
  const NSRect f = _webContentsView.frame;
  if (f.size.width < 1 || f.size.height < 1) {
    return;
  }
  NSEdgeInsets in = _insets;
  in.top = MAX(0, content.height - NSMaxY(f));
  in.bottom = MAX(0, NSMinY(f));
  // Up to 1.5 pt is the ghost's rounding against our own placement (a host-sized frame), not Chrome's UI.
  if (fabs(in.top - _insets.top) <= 1.5 && fabs(in.bottom - _insets.bottom) <= 1.5) {
    return;
  }
  // At most 10 changes a second (an infobar animates in ~8 layout steps): past that, one look again once the second is
  // over, so the insets settle on Chrome's last layout.
  const double now = NowMs();
  if (now - _foreignLayoutBurstStartMs > 1000) {
    _foreignLayoutBurstStartMs = now;
    _foreignLayoutBurst = 0;
    _foreignLayoutDeferred = NO;
  }
  if (++_foreignLayoutBurst > g_foreignLayoutBurstLimit) {
    if (!_foreignLayoutDeferred) {
      _foreignLayoutDeferred = YES;
      _foreignLayoutRateLimited++;
      __weak DewBrowser* weakSelf = self;
      const double wait = MAX(10.0, _foreignLayoutBurstStartMs + 1000 - now + 10);
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weakSelf followForeignLayout];
      });
    }
    return;
  }
  _foreignInsetUpdates++;
  if (_foreignInsetUpdates <= 5 || _foreignInsetUpdates % 50 == 0) {
    Log("browser %ld: Chrome's UI around the web contents changed: insets t=%.0f l=%.0f b=%.0f r=%.0f (were t=%.0f l=%.0f "
        "b=%.0f r=%.0f; update %ld)",
        (long)_handleIdentifier, in.top, in.left, in.bottom, in.right, _insets.top, _insets.left, _insets.bottom,
        _insets.right, (long)_foreignInsetUpdates);
  }
  if (!_foreignInsetsMeasured) {
    _firstInsets = in;
  }
  _insets = in;
  _maxInsetTop = MAX(_maxInsetTop, in.top);
  _foreignInsetsMeasured = YES;
  _followingForeignLayout = YES;  // our own frame changes below (and Chromium's layout inside them) are in step already
  _webContentsView.frame = NSMakeRect(in.left, in.bottom, host.width, host.height);
  [self syncContainerFrame];
  [self syncGeometry];
  _followingForeignLayout = NO;
  _foreignLayoutRecheck = YES;  // Chromium's layout for the new size, if it came inside the resize
  [self scheduleForeignLayoutRecheck];
}

- (void)scheduleForeignLayoutRecheck {
  if (!_foreignLayoutRecheck || !_foreignWindow || ChromeUITrackingDisabled()) {
    return;
  }
  _foreignLayoutRecheck = NO;
  __weak DewBrowser* weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    [weakSelf followForeignLayout];
  });
}

// Where an adopted window's web contents are on screen (what the host view shows): its content rect less the insets;
// empty when there is no Chrome UI above them (not adopted, nothing measured).
- (NSRect)webContentsRectInScreen {
  if (!_foreignWindow || _closed || !_ghostNSWindow || _insets.top < 1) {
    return NSZeroRect;
  }
  const NSRect c = [_ghostNSWindow contentRectForFrameRect:_ghostNSWindow.frame];
  return NSMakeRect(NSMinX(c) + _insets.left, NSMinY(c) + _insets.bottom, NSWidth(c) - _insets.left - _insets.right,
                    NSHeight(c) - _insets.top - _insets.bottom);
}

- (void)countChromeUIWindow:(NSString*)verdict {
  if (!_chromeUIWindows) {
    _chromeUIWindows = [NSMutableDictionary dictionary];
  }
  _chromeUIWindows[verdict] = @([_chromeUIWindows[verdict] integerValue] + 1);
}

- (void)popupChildReady:(DewBrowser*)child {
  if (_closed) {
    // The opener closed first, and its pending popups with it (-onBeforeClose): never handed to the app as a tab.
    [child close:YES];
    return;
  }
  for (auto it = _pendingPopups.begin(); it != _pendingPopups.end(); ++it) {
    if (it->second.child == child) {
      DewDisposition disposition = it->second.disposition;
      DewPopupFeatures* features = it->second.features;
      _pendingPopups.erase(it);
      [self.delegate browser:self didOpenChild:child disposition:disposition features:features];
      return;
    }
  }
  [self.delegate browser:self didOpenChild:child disposition:DewDispositionNewForegroundTab features:[DewPopupFeatures new]];
}

- (void)ghostWindowCreated:(CefRefPtr<CefWindow>)window {
  _ghostWindow = window;
  NSView* handle = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(window->GetWindowHandle());
  NSWindow* w = handle.window;
  if (!w) {
    Log("ghostWindowCreated: no NSWindow");
    return;
  }
  [self configureGhostNSWindow:w];
  cef_color_t bg = CefColorFromSRGB([self resolvedHostBackgroundColor]);
  _appliedGhostBg = bg;
  window->SetBackgroundColor(bg);
  if (_browserView) {
    _browserView->SetBackgroundColor(bg);
  }
  if (getenv("DEW_ENGINE_SHOW_GHOST")) {
    SetGhostOrderingAllowed(w, YES);
    window->Show();
    SetGhostOrderingAllowed(w, NO);
  }
  [self tryReparent];
}

- (void)configureGhostNSWindow:(NSWindow*)w {
  _ghostNSWindow = w;
  DewWeakBox* box = [DewWeakBox new];
  box.value = self;
  objc_setAssociatedObject(w, kGhostOwnerKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(w, kGhostMarkerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  // Install on the widget base before any confirmation sheet can open. CefNSWindow's subclass hooks alone
  // cannot intercept its NativeWidgetMacNSWindow sheets (a foreign-tab adoption might never happen).
  if (Class widgetWindow = NSClassFromString(@"NativeWidgetMacNSWindow")) {
    InstallGhostWindowHooks(widgetWindow);
  }
  InstallGhostWindowHooks(w.class);
  if (w.isKeyWindow) {
    // Chromium activated the window before we could configure it (e.g. adopted Chrome-UI windows): hand key
    // status to the frontmost real window.
    NSWindow* target = NSApp.mainWindow;
    if (!target || IsGhost(target) || target == w) {
      target = nil;
      for (NSWindow* o in NSApp.orderedWindows) {
        if (o != w && o.isVisible && !IsGhost(o) && o.canBecomeKeyWindow) {
          target = o;
          break;
        }
      }
    }
    [target makeKeyWindow];
  }
  w.alphaValue = 0.0;
  w.ignoresMouseEvents = YES;
  w.hasShadow = NO;
  w.opaque = NO;
  w.backgroundColor = NSColor.clearColor;
  w.excludedFromWindowsMenu = YES;
  w.animationBehavior = NSWindowAnimationBehaviorNone;
  // The hook on setCollectionBehavior: (InstallGhostWindowHooks) turns this into a ghost's behavior, now and whenever
  // Chromium sets it again.
  w.collectionBehavior = w.collectionBehavior;
  w.hidesOnDeactivate = NO;
  // Never saved for window restoration (Dew restores its pages itself): each move of the page (every frame of a sidebar,
  // focus-mode or split-screen motion) had AppKit encode the ghost's state, two blocking WindowServer calls each time.
  w.restorable = NO;
  if (NSView* content = w.contentView) {
    InstallContentViewHooks(content.class);
  }
}

- (void)tryReparent {
  if (_closed || _closeRequestedByApp || !_ghostNSWindow) {
    return;
  }
  NSView* content = _ghostNSWindow.contentView;
  if (!_compositorView || _compositorView.superview != _container) {
    NSView* comp = FindSubviewOfClass(content, @"ViewsCompositorSuperview", 0);
    if (comp) {
      _compositorView = comp;
    }
  }
  // The page's web contents view, and any other in the ghost: DevTools docked in this page's window (patch 0057), whose
  // view Chromium adds beside the page's. The page's is the one already known (Chromium re-attaching it), else the first.
  NSMutableArray<NSView*>* found = [NSMutableArray array];
  CollectSubviewsOfClass(content, @"WebContentsViewCocoa", 0, found);
  NSView* wcv = nil;
  if (_webContentsView && [found containsObject:_webContentsView]) {
    wcv = _webContentsView;
  } else if (!(_webContentsView && _webContentsView.superview == _container)) {
    wcv = found.firstObject;
  }
  for (NSView* other in found) {
    if (other != wcv) {
      [self adoptDockedDevToolsView:other];
    }
  }
  BOOL moved = NO;
  if (_compositorView && _compositorView.superview != _container) {
    [_compositorView removeFromSuperview];
    _compositorView.frame = _container.bounds;
    _compositorView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_container addSubview:_compositorView positioned:NSWindowBelow relativeTo:nil];
    moved = YES;
  }
  if (wcv && wcv.superview != _container) {
    if (_foreignWindow && !_foreignInsetsMeasured && wcv.window == _ghostNSWindow && !ChromeUITrackingDisabled()) {
      [self measureForeignInsets:_ghostNSWindow webContents:wcv];
      [self syncContainerFrame];
    }
    if (_webContentsView && _webContentsView != wcv) {
      Log("browser %ld: WebContentsViewCocoa replaced", (long)_handleIdentifier);
    }
    if (_reparentedAtMs > 0) {
      _reattachCount++;
      Log("browser %ld: Chromium re-attached WebContentsViewCocoa to the ghost (count=%ld); moving back",
          (long)_handleIdentifier, (long)_reattachCount);
    }
    NSRect frame = wcv.frame;
    // Chrome's layout of a window it created, before Dew sizes it (whether it's a popup isn't always known yet).
    if (_foreignWindow && _reparentedAtMs == 0 && !_ghostSizedByDew && _chromeWebContentsSize.width < 1 &&
        frame.size.width >= 1 && frame.size.height >= 1) {
      _chromeWebContentsSize = frame.size;
      if (_foreignWindowIsPopup) {
        [self reportForeignPopupSize:frame.size];
      }
    }
    [wcv removeFromSuperview];
    NSSize cs = _container.bounds.size;
    if ([self hasDockedDevTools]) {
      // Beside docked DevTools the page is where Chromium's layout put it (the DevTools front end's choice), in the
      // ghost's content view, which the container mirrors.
      wcv.frame = frame;
    } else {
      wcv.frame = NSMakeRect(_insets.left, _insets.bottom, cs.width - _insets.left - _insets.right,
                             cs.height - _insets.top - _insets.bottom);
    }
    [_container addSubview:wcv positioned:NSWindowAbove relativeTo:_dockedDevToolsView.superview == _container
                                                                       ? _dockedDevToolsView : _compositorView];
    _webContentsView = wcv;
    moved = YES;
  }
  if (_compositorView.superview == _container && _webContentsView.superview == _container) {
    if (_reparentedAtMs == 0) {
      _reparentedAtMs = NowMs();
      Log("browser %ld reparented after %.1f ms", (long)_handleIdentifier, _reparentedAtMs - _createdAtMs);
    }
    if (moved) {
      [self instrumentRenderWidgetView];
      [self updateGhostVisibility];
      [self syncGeometry];
      if (_wantsFocus) {
        if ([_hostView.window.firstResponder isKindOfClass:NSTextView.class]) {
          _wantsFocus = NO;
        } else {
          [self focusContent];
        }
      }
    }
    return;
  }
  // Views not created yet: retry shortly (1-2 ms for the first 6 tries so new tabs reparent without a 10 ms stall).
  if (++_reparentAttempts < 400) {
    const int64_t delayMs = _reparentAttempts <= 3 ? 1 : (_reparentAttempts <= 6 ? 2 : 10);
    __weak DewBrowser* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [weakSelf tryReparent];
    });
  } else {
    Log("browser %ld: giving up reparenting (comp=%p wcv=%p)", (long)_handleIdentifier, _compositorView, wcv);
  }
}

// DevTools docked in this page's own window (patch 0057): Chromium added its web contents view to the ghost beside the
// page's. It moves into the container under the page's view (Chromium's own order: the page over the DevTools view,
// which spans the whole area and draws around the page), keeping the frame Chromium gave it: the container mirrors the
// ghost's content view (no Chrome UI around a page's own window), so Chromium's later layouts land on it as they do on
// the page's. Not in a window Chrome made (its extension side panel's view stays in the ghost, as before).
- (void)adoptDockedDevToolsView:(NSView*)view {
  if (_foreignWindow || !dew::DevToolsDockEnabled() || view.superview == _container || !_cefBrowser ||
      !_cefBrowser->GetHost()->HasDevTools()) {
    return;
  }
  // DevTools opening docked: Chrome gives it the keyboard as it shows (⌥⌘J's Console prompt, ⌥⌘I's panel), here in the
  // ghost, where its view is first. That responder moves with the view and has the keyboard in the page's window, as in
  // Chrome. Not for the view coming back (the page shown again keeps the keyboard where Dew puts it), nor from a field of
  // Dew's being typed in.
  const BOOL opening = view != _dockedDevToolsView;
  NSResponder* ghostResponder = view.window.firstResponder;
  NSView* focused = [ghostResponder isKindOfClass:NSView.class] && [(NSView*)ghostResponder isDescendantOf:view]
                        ? (NSView*)ghostResponder
                        : nil;
  const NSRect frame = view.frame;
  [view removeFromSuperview];
  view.frame = frame;
  if (_webContentsView.superview == _container) {
    [_container addSubview:view positioned:NSWindowBelow relativeTo:_webContentsView];
  } else {
    [_container addSubview:view positioned:NSWindowAbove relativeTo:_compositorView];
  }
  _dockedDevToolsView = view;
  NSWindow* host = _hostView.window;
  if (opening && focused && _active && host && focused.window == host &&
      ![host.firstResponder isKindOfClass:NSTextView.class]) {
    const BOOL took = [host makeFirstResponder:focused];
    Log("browser %ld: docked DevTools opened, keyboard to %s: %d", (long)_handleIdentifier,
        NSStringFromClass(focused.class).UTF8String, took);
  }
  if (++_dockedDevToolsAdoptions <= 5 || _dockedDevToolsAdoptions % 50 == 0) {
    Log("browser %ld: docked DevTools view moved in beside the page (%s; page %s; count=%ld)", (long)_handleIdentifier,
        NSStringFromRect(frame).UTF8String, NSStringFromRect(_webContentsView.frame).UTF8String,
        (long)_dockedDevToolsAdoptions);
  }
}

- (BOOL)hasDockedDevTools {
  return _dockedDevToolsView && _dockedDevToolsView.superview == _container;
}

- (NSRect)pageContentFrame {
  return _webContentsView.superview == _container ? [_hostView convertRect:_webContentsView.frame fromView:_container]
                                                  : NSZeroRect;
}

- (NSRect)dockedDevToolsFrame {
  return [self hasDockedDevTools] ? [_hostView convertRect:_dockedDevToolsView.frame fromView:_container] : NSZeroRect;
}

- (void)closeDevTools {
  if (_cefBrowser) {
    _cefBrowser->GetHost()->CloseDevTools();
  }
}

// Chrome keeps DevTools' own settings in the profile's `devtools.preferences`, each value a JSON string; the front end
// reads them when it opens and writes `currentDockState` when its Dock side menu changes it.
- (BOOL)setDevToolsDockSide:(NSString*)side {
  static const char* kPrefs = "devtools.preferences";
  if (!_requestContext || !_requestContext->HasPreference(kPrefs) || !_requestContext->CanSetPreference(kPrefs)) {
    return NO;
  }
  CefRefPtr<CefValue> current = _requestContext->GetPreference(kPrefs);
  CefRefPtr<CefDictionaryValue> dict = current && current->GetType() == VTYPE_DICTIONARY
                                           ? current->GetDictionary()->Copy(false)
                                           : CefDictionaryValue::Create();
  dict->SetString("currentDockState", ToStd([NSString stringWithFormat:@"\"%@\"", side]));
  CefRefPtr<CefValue> value = CefValue::Create();
  value->SetDictionary(dict);
  CefString error;
  const bool ok = _requestContext->SetPreference(kPrefs, value, error);
  if (!ok) {
    Log("browser %ld: DevTools dock side not set (%s)", (long)_handleIdentifier, error.ToString().c_str());
  }
  return ok;
}

// The pending update of patch 0057: a mark on the page's web contents, read when DevTools opens; the profile's dock
// side stays as it is.
- (BOOL)setDevToolsInOwnWindow:(BOOL)ownWindow {
  if (!dew::DevToolsOwnWindowSupported()) {
    return NO;
  }
  __weak DewBrowser* weakSelf = self;
  [self whenCreated:^{
    DewBrowser* page = weakSelf;
    if (page && page->_cefBrowser) {
      dew::SetDevToolsOwnWindow(page->_cefBrowser->GetIdentifier(), ownWindow);
    }
  }];
  return YES;
}

- (BOOL)dockedDevToolsContainsView:(NSView*)view {
  NSView* docked = _dockedDevToolsView;
  return view && docked && docked.superview == _container && [view isDescendantOf:docked];
}

- (void)ghostContentChanged {
  if (_closed || !_ghostNSWindow) {
    return;
  }
  NSView* wcv = FindSubviewOfClass(_ghostNSWindow.contentView, @"WebContentsViewCocoa", 0);
  NSView* comp = FindSubviewOfClass(_ghostNSWindow.contentView, @"ViewsCompositorSuperview", 0);
  if (wcv || comp) {
    [self tryReparent];
  }
}

- (void)ghostWindowDestroyed {
  Log("browser %ld ghost destroyed", (long)_handleIdentifier);
  [self detachGhostFromParent];
  [_compositorView removeFromSuperview];
  _compositorView = nil;
  _ghostNSWindow = nil;
  _ghostWindow = nullptr;
}

- (void)ghostActivationRequested {
  // Chromium wants the page's window activated (window.focus(), PiP "back to tab", extension
  // tabs.update({active}), ...). Never activate the ghost; the app decides.
  if ([objc_getAssociatedObject(_ghostNSWindow, kGhostKeyAllowedKey) boolValue]) {
    return;
  }
  DewActivationReason reason = DewActivationReasonPageFocus;
  NSString* detail = @"window.focus";
  if (_isInPictureInPicture || _docPiP) {
    reason = DewActivationReasonPictureInPictureReturn;
    detail = @"picture-in-picture";
  }
  Log("browser %ld requested activation (%s)", (long)_handleIdentifier, detail.UTF8String);
  __weak DewBrowser* weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (s && !s->_closed) {
      [s.delegate browser:s requestsActivation:reason detail:detail];
    }
  });
}

// MARK: Geometry & visibility

// The host window must be on screen: a ghost attached (addChildWindow:) to a window that has never been ordered in
// is ordered in by AppKit without Chromium seeing a visibility change, and its widget stays "hidden" — no frames,
// no resizes (E2E / UI embed views before showing the window). The window's notifications re-run this
// (`observeFirstResponder`), as does the host view landing in a window as it lays out. The app also posts
// DewHostWindowShown when a window comes on screen: AppKit promises no occlusion change for a window that comes up
// covered, and no key change when Dew isn't active.
- (BOOL)shouldShowGhost {
  return !_closed && _active && _ghostNSWindow && _hostView.window && _hostView.window.isVisible &&
         !_hostView.isHiddenOrHasHiddenAncestor && _compositorView.superview == _container;
}

- (void)detachGhostFromParent {
  if (_parentWindow && _ghostNSWindow) {
    [_parentWindow removeChildWindow:_ghostNSWindow];
  }
  if (_ghostNSWindow) {
    objc_setAssociatedObject(_ghostNSWindow, kGhostAppliedOrderKey, nil, OBJC_ASSOCIATION_ASSIGN);
  }
  _parentWindow = nil;
  if (_ghostNSWindow && _ghostNSWindow.isVisible) {
    [_ghostNSWindow orderOut:nil];
  }
  _ghostVisible = NO;
}

static void InstallOcclusionCheckerHook(void);
static void ScheduleChromiumOcclusionUpdate();
static void ScheduleChromiumOcclusionUpdateAfterCommit();

- (void)updateGhostVisibility {
  const BOOL wasEverShown = _everShownInWindow;
  BOOL show = [self shouldShowGhost];
  NSWindow* host = _hostView.window;
  if (show) {
    _everShownInWindow = YES;
    [self syncGeometry];
    if (_parentWindow != host && [GhostsOffWindows() containsObject:host]) {
      // Off its window while it's brought forward from another desktop (`+setGhostsOff:forWindow:`): attached once let go.
    } else if (_parentWindow != host) {
      if (_parentWindow) {
        [_parentWindow removeChildWindow:_ghostNSWindow];
      }
      const NSWindowOrderingMode ghostOrder = GhostDesiredOrder(_ghostNSWindow);
      objc_setAssociatedObject(_ghostNSWindow, kGhostAppliedOrderKey, @(ghostOrder), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      SetGhostOrderingAllowed(_ghostNSWindow, YES);
      if (host.isVisible) {
        [_ghostNSWindow orderWindow:ghostOrder relativeTo:host.windowNumber];
      }
      [host addChildWindow:_ghostNSWindow ordered:ghostOrder];
      SetGhostOrderingAllowed(_ghostNSWindow, NO);
      _parentWindow = host;
      // Ordering the ghost in shows the page to Chromium, which puts back a dialog it hid with the page (print preview
      // left open while another page showed) inside that -orderWindow:, before the ghost has a parent for the
      // addChildWindow: hook to raise it from. So the order chosen above can be out of date: asked again now (nothing
      // happens when it still holds).
      SyncGhostWindowOrder(_ghostNSWindow, host);
      id d = _ghostNSWindow.delegate;
      if ([d respondsToSelector:NSSelectorFromString(@"onWindowOrderChanged:")]) {
        ((void (*)(id, SEL, id))objc_msgSend)(d, NSSelectorFromString(@"onWindowOrderChanged:"), nil);
      }
    }
    _ghostVisible = YES;
    if (host) {
      const BOOL hostVisible = (host.occlusionState & NSWindowOcclusionStateVisible) != 0;
      if (!wasEverShown) {
        InstallOcclusionCheckerHook();
        NSNumber* lastVisibleObj = objc_getAssociatedObject(host, &kHostWindowLastVisiblePageAt);
        const BOOL recentlyVisible =
            hostVisible &&
            (host.isKeyWindow ||
             (lastVisibleObj != nil && (DewUptime() - lastVisibleObj.doubleValue) < 1.0) ||
             (host.isVisible && LiveBrowsers().count <= 1));
        if (recentlyVisible) {
          // Key, recently-visible, or first cold-launch host window: run the 10-17 ms WindowServer occlusion pass
          // immediately after Core Animation commits (same run-loop pass, order 2000002) instead of stalling first paint.
          ScheduleChromiumOcclusionUpdateAfterCommit();
        } else {
          ScheduleChromiumOcclusionUpdate();
        }
      }
      if (hostVisible && _webContentsView && _webContentsView.superview == _container) {
        objc_setAssociatedObject(host, &kHostWindowLastVisiblePageAt, @(DewUptime()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      }
    }
  } else if (_ghostVisible || _parentWindow || (_ghostNSWindow && _ghostNSWindow.isVisible)) {
    [self scheduleGhostDetach];
  }
  if (_pageWidthFitVisible != show) {
    _pageWidthFitVisible = show;
    if ([self.delegate respondsToSelector:@selector(browserPageWidthFitViewportChanged:)]) {
      [self.delegate browserPageWidthFitViewportChanged:self];
    }
  }
}

// A page leaving the screen (another page shown, ⌘T's fresh New Page, a page into a mini-window): its ghost window is
// ordered out once the frame's commit is done, as `syncGeometry` waits for it: inside the commit, `orderOut:` blocked
// the frame on WindowServer (8 ms of ⌘T's first frame). The ghost is invisible and ignores
// the mouse, so the turn it stays changes nothing; if the page came back meanwhile, it stays.
- (void)scheduleGhostDetach {
  if (_ghostDetachScheduled) {
    return;
  }
  _ghostDetachScheduled = YES;
  __weak DewBrowser* weakSelf = self;
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, false, 2000001, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
        DewBrowser* s = weakSelf;
        if (s && s->_ghostDetachScheduled) {
          s->_ghostDetachScheduled = NO;
          if (![s shouldShowGhost] && (s->_ghostVisible || s->_parentWindow || (s->_ghostNSWindow && s->_ghostNSWindow.isVisible))) {
            [s detachGhostFromParent];
          }
        }
      });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

+ (void)setGhostsOff:(BOOL)off forWindow:(NSWindow*)window {
  NSHashTable<NSWindow*>* windows = GhostsOffWindows();
  if (off) {
    [windows addObject:window];
    for (DewBrowser* browser in LiveBrowsers().allObjects) {
      NSWindow* ghost = browser->_ghostNSWindow;
      if (browser->_parentWindow != window || !ghost) {
        continue;
      }
      [window removeChildWindow:ghost];
      objc_setAssociatedObject(ghost, kGhostAppliedOrderKey, nil, OBJC_ASSOCIATION_ASSIGN);
      browser->_parentWindow = nil;
      if (ghost.isVisible && ghost.onActiveSpace) {
        [ghost orderOut:nil];
      }
    }
    return;
  }
  if (![windows containsObject:window]) {
    return;
  }
  [windows removeObject:window];
  for (DewBrowser* browser in LiveBrowsers().allObjects) {
    if (browser->_hostView.window == window && browser->_parentWindow != window) {
      [browser updateGhostVisibility];
    }
  }
}

+ (void)setGhostMovesHeld:(BOOL)held forWindow:(NSWindow*)window {
  DewPumpNoteActivity();  // a shell motion starts or ends: the message pump keeps its busy bound for 2 s (DewPumpBound.h)
  NSHashTable<NSWindow*>* windows = GhostMovesHeldWindows();
  if (held) {
    [windows addObject:window];
    return;
  }
  if (![windows containsObject:window]) {
    return;
  }
  [windows removeObject:window];
  for (DewBrowser* browser in LiveBrowsers().allObjects) {
    if (browser->_hostView.window != window) {
      continue;
    }
    if (browser->_ghostMoveHeld) {
      [browser syncGeometry];
    }
    if (browser->_pageWidthFitVisible && browser.supportsPageWidthFit &&
        [browser.delegate respondsToSelector:@selector(browserPageWidthFitMotionEnded:)]) {
      [browser.delegate browserPageWidthFitMotionEnded:browser];
    }
    if (browser->_topSampleWanted) {
      [browser pumpTopSample];  // a top-color capture held through the slide
    } else {
      [browser pumpThumbnailIfNeeded];
    }
  }
}

+ (BOOL)setDividerResizeActive:(BOOL)active forHostView:(NSView*)view onReady:(nullable void (^)(void))onReady {
  if (![view isKindOfClass:DewHostView.class]) {
    return NO;
  }
  DewBrowser* owner = ((DewHostView*)view).owner;
  if (!owner) {
    return NO;
  }
  [owner setDividerResizeActive:active onReady:onReady];
  return YES;
}

+ (BOOL)canApplyDividerResizeForHostView:(NSView*)view size:(NSSize)size {
  if (![view isKindOfClass:DewHostView.class]) {
    return YES;
  }
  DewBrowser* owner = ((DewHostView*)view).owner;
  return owner ? [owner canApplyDividerResizeTo:size] : YES;
}

- (void)cancelDividerResizeTimer {
  if (_dividerResizeTimer) {
    dispatch_source_cancel(_dividerResizeTimer);
    _dividerResizeTimer = nil;
  }
}

- (BOOL)hostViewSizeDiffersFromLastSync {
  const NSSize size = _hostView.bounds.size;
  if (!(size.width >= 1 && size.height >= 1)) {
    return NO;
  }
  return fabs(size.width - _lastSyncedHostSize.width) >= 0.01 || fabs(size.height - _lastSyncedHostSize.height) >= 0.01;
}

- (BOOL)dividerResizeGatedForSize:(NSSize)size {
  if (!_dividerResizeActive || kPageResizeInLayout || _autoResize || _foreignWindow) {
    return NO;
  }
  // A host-only resize must not start a fresh clipping allowance while the renderer is still behind.
  // A forced fit starts a new sequence, so a late acknowledgement cannot release the newer frame.
  if (_lastSyncedHostSize.width - size.width >= DewDividerMaxOverhang ||
      _lastSyncedHostSize.height - size.height >= DewDividerMaxOverhang) {
    return NO;
  }
  return _dividerResizeInFlight || DewUptime() < _dividerResizeNextAllowed;
}

- (void)armDividerResizeTimerForDelay:(NSTimeInterval)delay isTimeout:(BOOL)isTimeout {
  if (!isTimeout && _dividerResizeTimer) {
    return;
  }
  [self cancelDividerResizeTimer];
  const int seq = _dividerResizeSeq;
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  const uint64_t ns = (uint64_t)MAX(1.0, delay * (double)NSEC_PER_SEC);
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)ns), DISPATCH_TIME_FOREVER, 2 * NSEC_PER_MSEC);
  __weak DewBrowser* weakSelf = self;
  dispatch_source_set_event_handler(timer, ^{
    DewBrowser* s = weakSelf;
    if (!s || s->_dividerResizeTimer != timer) {
      return;
    }
    [s cancelDividerResizeTimer];
    if (!s->_dividerResizeActive || s->_dividerResizeSeq != seq) {
      return;
    }
    if (isTimeout) {
      [s completeDividerResizeFrameWaitRendered:NO];
    } else {
      [s flushPendingDividerResize];
    }
  });
  _dividerResizeTimer = timer;
  dispatch_resume(timer);
}

- (void)armDividerResizeCooldownIfNeeded {
  if (!_dividerResizeActive || _dividerResizeInFlight) {
    return;
  }
  const NSTimeInterval delay = MAX(0.0, _dividerResizeNextAllowed - DewUptime());
  [self armDividerResizeTimerForDelay:delay isTimeout:NO];
}

- (void)setDividerResizeActive:(BOOL)active onReady:(nullable void (^)(void))onReady {
  if (active) {
    _dividerResizeReady = [onReady copy];
    if (_dividerResizeActive) {
      return;
    }
    DewPumpNoteActivity();
    _dividerResizeActive = YES;
    ++g_activeDividerResizes;
    _dividerResizeInFlight = NO;
    _dividerResizePending = NO;
    _dividerResizeNextAllowed = 0;
    [_hostView captureWindowHorizontalBounds];
    return;
  }
  if (!_dividerResizeActive) {
    _dividerResizeReady = nil;
    return;
  }
  DewPumpNoteActivity();
  _dividerResizeActive = NO;
  g_activeDividerResizes = MAX(0, g_activeDividerResizes - 1);
  _dividerResizeInFlight = NO;
  _dividerResizePending = NO;
  _dividerResizeNextAllowed = 0;
  _dividerResizeReady = nil;
  ++_dividerResizeSeq;
  [self cancelDividerResizeTimer];
  if (!_closed) {
    if (_ghostMoveHeld || [self hostViewSizeDiffersFromLastSync]) {
      [self syncGeometry];
    }
    [self topEdgeGeometryChanged];
    if (_pageWidthFitVisible && self.supportsPageWidthFit &&
        [self.delegate respondsToSelector:@selector(browserPageWidthFitMotionEnded:)]) {
      [self.delegate browserPageWidthFitMotionEnded:self];
    }
    if (_topSampleWanted) {
      [self pumpTopSample];
    } else {
      [self pumpThumbnailIfNeeded];
    }
  }
}

- (BOOL)isDividerResizeActive {
  return _dividerResizeActive;
}

- (BOOL)canApplyDividerResizeTo:(NSSize)size {
  if (![self dividerResizeGatedForSize:size]) {
    return YES;
  }
  _dividerResizePending = YES;
  [self armDividerResizeCooldownIfNeeded];
  return NO;
}

- (void)beginDividerResizeFrameWait {
  if (!_dividerResizeActive || kPageResizeInLayout || _autoResize || _foreignWindow) {
    return;
  }
  [self cancelDividerResizeTimer];
  _dividerResizePending = NO;
  _dividerResizeSentAt = DewUptime();
  _dividerResizeNextAllowed = _dividerResizeSentAt + kDividerResizeMinInterval;
  const int seq = ++_dividerResizeSeq;
  CefRefPtr<CefFrame> main = (_active && _ghostVisible && !_closed && !_discarded && _cefBrowser)
                                 ? _cefBrowser->GetMainFrame()
                                 : nullptr;
  if (main && main->IsValid()) {
    _dividerResizeInFlight = YES;
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_RESIZE_ACK);
    msg->GetArgumentList()->SetInt(0, seq);
    main->SendProcessMessage(PID_RENDERER, msg);
    [self armDividerResizeTimerForDelay:kDividerResizeAckTimeout isTimeout:YES];
  } else {
    _dividerResizeInFlight = NO;
  }
}

- (void)completeDividerResizeFrameWaitRendered:(BOOL)rendered {
  if (!_dividerResizeActive || !_dividerResizeInFlight) {
    return;
  }
  [self cancelDividerResizeTimer];
  _dividerResizeInFlight = NO;
  const NSTimeInterval now = DewUptime();
  const NSTimeInterval elapsed = MAX(0.0, now - _dividerResizeSentAt);
  if (!rendered) {
    _dividerResizeNextAllowed = MAX(_dividerResizeNextAllowed, _dividerResizeSentAt + 0.05);
  } else if (elapsed > kDividerResizeMinInterval) {
    const NSTimeInterval cooldown = MIN(kDividerResizeMaxCooldown, MAX(0.0, elapsed - kDividerResizeSlowThreshold));
    _dividerResizeNextAllowed = now + cooldown;
  } else {
    _dividerResizeNextAllowed = MAX(_dividerResizeNextAllowed, _dividerResizeSentAt + kDividerResizeMinInterval);
  }
  if (_dividerResizePending || [self hostViewSizeDiffersFromLastSync]) {
    if (now >= _dividerResizeNextAllowed) {
      [self flushPendingDividerResize];
    } else {
      [self armDividerResizeTimerForDelay:_dividerResizeNextAllowed - now isTimeout:NO];
    }
  }
}

- (void)flushPendingDividerResize {
  if (!_dividerResizeActive || _dividerResizeInFlight) {
    return;
  }
  [self cancelDividerResizeTimer];
  _dividerResizePending = NO;
  void (^ready)(void) = _dividerResizeReady;
  if (ready) {
    ready();
  }
  if (_dividerResizeActive && !_dividerResizeInFlight && !_geometrySyncScheduled && [self hostViewSizeDiffersFromLastSync]) {
    [self syncGeometry];
  }
}

- (void)syncGeometry {
  [self applyDetachedSizeIfDue];
  if (!_ghostNSWindow || _closed) {
    return;
  }
  NSWindow* host = _hostView.window;
  NSSize size = _hostView.bounds.size;
  if (!(size.width >= 1 && size.height >= 1)) {  // NaN too
    return;
  }
  NSRect frameInScreen;
  if (host) {
    if (!_internal && !_autoResize && !_foreignWindowIsPopup && size.width >= 400 && size.height >= 300) {
      g_lastActiveHostSize = size;
    }
    NSRect inWindow = [_hostView convertRect:_hostView.bounds toView:nil];
    frameInScreen = [host convertRectToScreen:inWindow];
  } else {
    frameInScreen = NSMakeRect(_lastGhostFrame.origin.x, _lastGhostFrame.origin.y, size.width, size.height);
  }
  frameInScreen = NSIntegralRect(frameInScreen);
  // Never ask Chromium for a surface larger than the GPU's max texture size (16384 px): an oversized ghost made
  // the shared image allocation fail and the GPU context was lost for every browser (nothing painted anymore).
  const CGFloat scale = MAX(1.0, host.backingScaleFactor ?: _ghostNSWindow.backingScaleFactor);
  const CGFloat maxPoints = floor(16384.0 / scale) - 2 * MAX(_insets.left + _insets.right, _insets.top + _insets.bottom);
  if (frameInScreen.size.width > maxPoints || frameInScreen.size.height > maxPoints) {
    frameInScreen.size.width = MIN(frameInScreen.size.width, maxPoints);
    frameInScreen.size.height = MIN(frameInScreen.size.height, maxPoints);
    if (!_loggedOversize) {
      _loggedOversize = YES;
      Log("browser %ld: host view %.0fx%.0f exceeds the max surface size; clamped", (long)_handleIdentifier,
          size.width, size.height);
    }
  }
  // Chrome-UI windows keep their tab strip / toolbar above the web contents: extend the ghost (and the
  // compositor container, clipped by hostView) so the web contents land exactly on hostView.
  frameInScreen = NSMakeRect(frameInScreen.origin.x - _insets.left, frameInScreen.origin.y - _insets.bottom,
                             frameInScreen.size.width + _insets.left + _insets.right,
                             frameInScreen.size.height + _insets.top + _insets.bottom);
  NSRect containerFrame = NSMakeRect(-_insets.left, -_insets.bottom, size.width + _insets.left + _insets.right,
                                     size.height + _insets.top + _insets.bottom);
  if (_dividerResizeActive && [self dividerResizeGatedForSize:size] && !NSEqualSizes(frameInScreen.size, _lastGhostFrame.size)) {
    _dividerResizePending = YES;
    [self armDividerResizeCooldownIfNeeded];
    return;
  }
  const BOOL containerFrameChanged = !NSEqualRects(_container.frame, containerFrame);
  if (containerFrameChanged) {
    _container.frame = containerFrame;
  }
  if (NSEqualRects(frameInScreen, _lastGhostFrame) && NSEqualRects(_ghostNSWindow.frame, frameInScreen)) {
    _lastSyncedHostSize = size;
    [self scheduleContentFill];
    [self scheduleForeignLayoutRecheck];
    return;
  }
  // The window's shell is sliding and only the position changed: the ghost stays until the slide ends. Input methods
  // still get fresh coordinates (their caret rect comes from the view, not the ghost). Not while VoiceOver or Switch
  // Control runs: the page's bounds macOS accessibility reads follow the ghost (below), and they read them mid-slide.
  if (host && ([GhostMovesHeldWindows() containsObject:host] || _dividerResizeActive) &&
      NSEqualSizes(frameInScreen.size, _lastGhostFrame.size) &&
      NSEqualRects(_ghostNSWindow.frame, [_ghostNSWindow frameRectForContentRect:_lastGhostFrame]) &&
      !NSWorkspace.sharedWorkspace.voiceOverEnabled && !NSWorkspace.sharedWorkspace.switchControlEnabled) {
    _ghostMoveHeld = YES;
    _lastSyncedHostSize = size;
    [[self renderWidgetView].inputContext invalidateCharacterCoordinates];
    [self scheduleContentFill];
    return;
  }
  _ghostMoveHeld = NO;
  NSRect windowFrame = [_ghostNSWindow frameRectForContentRect:frameInScreen];
  // A host view laid out at an infinite or NaN place (a shell layout bug) converts to a frame AppKit refuses with an
  // exception, which ends the app (a window resized to its smallest, 2026-11-19). The ghost stays where it was until
  // the host view is somewhere real again; the page only misses that frame's move.
  if (!dew::GhostFrameIsPlaceable(windowFrame)) {
    if (!_loggedUnplaceable) {
      _loggedUnplaceable = YES;
      Log("browser %ld: host view laid out off any screen (%g, %g, %g x %g); ghost left in place", (long)_handleIdentifier,
          windowFrame.origin.x, windowFrame.origin.y, windowFrame.size.width, windowFrame.size.height);
    }
    return;
  }
  const bool viewportChanged = !NSEqualSizes(_lastGhostFrame.size, frameInScreen.size);
  _lastGhostFrame = frameInScreen;
  _lastSyncedHostSize = size;
  if (_dividerResizeActive) { [_hostView captureWindowHorizontalBounds]; }
  const BOOL ghostFrameAlreadyMatches = NSEqualRects(_ghostNSWindow.frame, windowFrame);
  _ghostSizedByDew = YES;
  if (!ghostFrameAlreadyMatches) {
    _settingGhostFrame = YES;
    [_ghostNSWindow setFrame:windowFrame display:NO];
    _settingGhostFrame = NO;
  }
  [self enforceContentFill];
  if (_dividerResizeActive && viewportChanged) {
    [self beginDividerResizeFrameWait];
  }
  if (!ghostFrameAlreadyMatches || containerFrameChanged) {
    // Moving an ancestor (sidebar / split-pane layout) leaves the render widget's own frame unchanged. Chromium
    // does not observe ancestor layout, so its cached GetViewBounds() — used by macOS accessibility — otherwise keeps
    // the old screen position even though firstRectForCharacterRange is correct. (The SMS code bubble is placed from
    // the view's frame instead: DewEngineCore's InstallOneTimeCodeAnchorFix.)
    NSView* rwhv = [self renderWidgetView];
    for (NSString* name in @[ @"sendWindowFrameInScreenToHost", @"sendViewBoundsInWindowToHost" ]) {
      SEL selector = NSSelectorFromString(name);
      if ([rwhv respondsToSelector:selector]) {
        ((void (*)(id, SEL))objc_msgSend)(rwhv, selector);
      }
    }
    [rwhv.inputContext invalidateCharacterCoordinates];
  }
  [self scheduleContentFill];
  [self scheduleForeignLayoutRecheck];
  if (viewportChanged && [self.delegate respondsToSelector:@selector(browserPageWidthFitViewportChanged:)]) {
    [self.delegate browserPageWidthFitViewportChanged:self];
  }
}

// The host view's frame, its superview's and every ancestor's each notify here (origin and size apart): an animation
// frame or a split divider step sent several per run-loop pass, each moving the ghost window and messaging the renderer.
// All of it is synced once per pass, after Core Animation's commit and before the next event is handled (input and IME
// coordinates stay current); the compositor container too, unless it follows the host at once (not
// `containerHeldFromLayout`, or the kill switch DEW_PAGE_RESIZE_IN_LAYOUT=1).
- (void)hostViewGeometryChanged {
  if (_dividerResizeActive && !kPageResizeInLayout && !_autoResize && !_foreignWindow) {
    if (![self hostViewSizeDiffersFromLastSync]) {
      if (!NSWorkspace.sharedWorkspace.voiceOverEnabled && !NSWorkspace.sharedWorkspace.switchControlEnabled) {
        _ghostMoveHeld = YES;
        [[self renderWidgetView].inputContext invalidateCharacterCoordinates];
        return;
      }
    } else if ([self dividerResizeGatedForSize:_hostView.bounds.size]) {
      _dividerResizePending = YES;
      [self armDividerResizeCooldownIfNeeded];
      return;
    }
  }
  if (![self containerHeldFromLayout]) {
    [self syncContainerFrame];
  }
  [self scheduleGeometrySync];
  [self topEdgeGeometryChanged];
}

// The container follows the host after the pass's commit (`-[DewHostView resizeSubviewsWithOldSize:]`): a page shown in a
// window, whose geometry sync sizes it (it has a ghost), and not one Chromium sizes or lays out itself (auto-resizing
// extension popups, Chrome-created windows). Out of a window, or before the ghost exists, it follows at once, as before.
- (NSView*)containerHeldFromLayout {
  if (kPageResizeInLayout || _closed || !_ghostNSWindow || !_hostView.window || _autoResize || _foreignWindow) {
    return nil;
  }
  return _container;
}

- (void)syncContainerFrame {
  NSSize size = _hostView.bounds.size;
  if (!_ghostNSWindow || _closed || size.width < 1 || size.height < 1) {
    return;
  }
  NSRect containerFrame = NSMakeRect(-_insets.left, -_insets.bottom, size.width + _insets.left + _insets.right,
                                     size.height + _insets.top + _insets.bottom);
  if (!NSEqualRects(_container.frame, containerFrame)) {
    _container.frame = containerFrame;
  }
}

- (void)scheduleGeometrySync {
  if (_geometrySyncScheduled) {
    return;
  }
  _geometrySyncScheduled = YES;
  __weak DewBrowser* weakSelf = self;
  // Order 2,000,001: after the commit observer (2,000,000) of the same pass; `exit`: before an event is dispatched.
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, false, 2000001, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
        DewBrowser* s = weakSelf;
        if (s && s->_geometrySyncScheduled) {
          s->_geometrySyncScheduled = NO;
          [s syncGeometry];
        }
      });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
  // Asked during that commit (layout): the next pass comes at once.
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (void)topEdgeGeometryChanged {
  const CGFloat width = _hostView.bounds.size.width;
  if (fabs(width - _lastHostWidth) < 0.5) {
    return;
  }
  _lastHostWidth = width;
  [self topEdgeLayoutChanged];
}

// The page's top can look different at another layout width (split screen, window or sidebar resize, zoom; a gradient
// laid out in pixels, a responsive header): measure it once more after the change has settled. Nothing is captured
// while it keeps changing (`scheduleTopColorSample:` defers captures until it settles).
- (void)topEdgeLayoutChanged {
  _lastWidthChangeTime = DewUptime();
  ++_activityGeneration;
  _topSampleGeometryRetries = 0;
  _topChurnInterval = 1.0;  // the edge shown was measured at the old width: no backoff before the new one
  _topDynamicRefreshUnchanged = 0;
  if (!_topEdgeSampled) {
    return;  // the document's own samples are still to come
  }
  const NSUInteger settle = ++_topEdgeSettleCount;
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTopSampleWidthSettle * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (s && s->_topEdgeSettleCount == settle &&
        (fabs(s->_hostView.bounds.size.width - s->_topEdgeWidth) >= 0.5 || fabs(s->_zoomLevel - s->_topEdgeZoom) > 0.0001)) {
      [s scheduleTopColorSample:0];
    }
  });
}

// Chromium's occlusion checker keeps an "occluded" flag per window and ignores occlusion changes of windows that hold no
// page. A page moved into a window that was uncovered while it held none (the main window while its page was in a
// mini-window) reads the stale flag and stays occluded: no frames, no scrolling (seen 2026-10-29 with a page picked in
// ⌥⌘N's bar over another app, then brought back). The checker recomputes every window's flag on the next turn.
static void ScheduleChromiumOcclusionUpdate() {
  InstallOcclusionCheckerHook();
  Class checker = NSClassFromString(@"WebContentsOcclusionCheckerMac");
  SEL shared = NSSelectorFromString(@"sharedInstance");
  SEL schedule = NSSelectorFromString(@"scheduleOcclusionStateUpdates");
  if (![checker respondsToSelector:shared]) {
    return;
  }
  id instance = ((id (*)(id, SEL))objc_msgSend)(checker, shared);
  if ([instance respondsToSelector:schedule]) {
    ((void (*)(id, SEL))objc_msgSend)(instance, schedule);
  }
}

// Whether a window in front of `window` in WindowServer's order now covers its frame, by the checker's own test of what
// can cover (`-windowCanOccludeOtherWindows:`). Unknown (no such test, `window` not listed): YES, the checker's answer.
static BOOL CoveredInWindowServerOrder(id checker, NSWindow* window) {
  SEL canOcclude = NSSelectorFromString(@"windowCanOccludeOtherWindows:");
  NSArray<NSNumber*>* numbers = [NSWindow windowNumbersWithOptions:0];  // this app's, front to back
  if (![checker respondsToSelector:canOcclude] || ![numbers containsObject:@(window.windowNumber)]) {
    return YES;
  }
  for (NSNumber* number in numbers) {
    if (number.integerValue == window.windowNumber) {
      return NO;
    }
    NSWindow* front = [NSApp windowWithWindowNumber:number.integerValue];
    if (front.isVisible && ((BOOL (*)(id, SEL, id))objc_msgSend)(checker, canOcclude, front) &&
        NSContainsRect(front.frame, window.frame)) {
      return YES;
    }
  }
  return YES;
}

// Chromium's occlusion checker (its own test of what covers a window, beside macOS's) counts a window as covered when
// the key or main window at its level contains its frame, even listed behind it: it takes the window list for stale
// then (a window made active before WindowServer reorders, ⌘`). A mini-window in front of the main window, which stays
// key and main, would be "covered": its pages marked occluded, and a pop-up shown there again (after its own question)
// hidden, so the first click on its page would only make the window key. A window macOS says is on screen is covered
// only when one in front of it in WindowServer's order now covers it. Only a "covered" answer is asked again: one the
// checker gives as not covered, or with the displays asleep, stands. Chromium 158.0.8127.108 added the active window's
// root to the test (`-isWindowOccluded:windowList:activeRootWindow:`); earlier engines have the two-argument one.
static void InstallOcclusionCheckerHook(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class cls = NSClassFromString(@"WebContentsOcclusionCheckerMac");
    SEL withRoot = NSSelectorFromString(@"isWindowOccluded:windowList:activeRootWindow:");
    SEL withoutRoot = NSSelectorFromString(@"isWindowOccluded:windowList:");
    Ivar asleep = cls ? class_getInstanceVariable(cls, "_displaysAreAsleep") : nullptr;
    const BOOL hasRoot = cls && class_getInstanceMethod(cls, withRoot);
    if (!cls || !(hasRoot || class_getInstanceMethod(cls, withoutRoot)) || !asleep) {
      // A selector or ivar renamed in an engine update shows here: mini-windows over the main window read as covered again.
      Log("occlusion checker hook: not installed (WebContentsOcclusionCheckerMac changed)");
      return;
    }
    const ptrdiff_t asleepOffset = ivar_getOffset(asleep);
    // The checker's answer for a window macOS says is on screen, asked again in WindowServer's order.
    BOOL (^recheck)(id, NSWindow*, BOOL) = ^BOOL(id checker, NSWindow* window, BOOL occluded) {
      const BOOL displaysAsleep = *(BOOL*)((uint8_t*)(__bridge void*)checker + asleepOffset);
      if (!occluded || displaysAsleep || !(window.occlusionState & NSWindowOcclusionStateVisible)) {
        return occluded;
      }
      const BOOL covered = CoveredInWindowServerOrder(checker, window);
      static NSUInteger uncovered = 0;
      if (!covered && (++uncovered <= 3 || uncovered % 50 == 0)) {
        Log("occlusion checker: a window in front was counted as covered; not covered in WindowServer's order "
            "(%lu so far)", (unsigned long)uncovered);
      }
      return covered;
    };
    if (hasRoot) {
      Hook(cls, withRoot, ^id(IMP orig) {
        return ^BOOL(id self, NSWindow* window, NSArray* list, NSWindow* activeRoot) {
          return recheck(self, window, ((BOOL (*)(id, SEL, id, id, id))orig)(self, withRoot, window, list, activeRoot));
        };
      });
    } else {
      Hook(cls, withoutRoot, ^id(IMP orig) {
        return ^BOOL(id self, NSWindow* window, NSArray* list) {
          return recheck(self, window, ((BOOL (*)(id, SEL, id, id))orig)(self, withoutRoot, window, list));
        };
      });
    }
  });
}

// The checker outlives CefShutdown (a static, its window observers still on), but its delayed
// `-performOcclusionStateUpdates` first asks Chromium's content client, which CefShutdown frees: one queued by a window
// closing at quit (Chromium's own, as the engine shuts down) and run after CefShutdown crashed (EXC_BAD_ACCESS on the
// freed client). `-scheduleOcclusionStateUpdates` queues one only while `_occlusionStateUpdatesAreScheduled` is off and
// only `-performOcclusionStateUpdates` turns it off, so with it on and the queued one canceled (as the checker's own
// -dealloc does) none runs again. Without the ivar (renamed in an engine update) only the queued one is canceled.
// DEW_ENGINE_OCCLUSION_AT_SHUTDOWN_OLD=1: left as it was (the quit test's before).
id dew::QuietOcclusionCheckerForShutdown(void) {
  Class cls = NSClassFromString(@"WebContentsOcclusionCheckerMac");
  SEL shared = NSSelectorFromString(@"sharedInstance");
  if (![cls respondsToSelector:shared]) {
    return nil;
  }
  id checker = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
  const char* old = getenv("DEW_ENGINE_OCCLUSION_AT_SHUTDOWN_OLD");
  if (!checker || (old && strcmp(old, "1") == 0)) {
    return checker;
  }
  if (Ivar scheduled = class_getInstanceVariable(cls, "_occlusionStateUpdatesAreScheduled")) {
    *(BOOL*)((uint8_t*)(__bridge void*)checker + ivar_getOffset(scheduled)) = YES;
  } else {
    Log("shutdown: occlusion checker's _occlusionStateUpdatesAreScheduled not found; only its queued update canceled");
  }
  [NSObject cancelPreviousPerformRequestsWithTarget:checker
                                           selector:NSSelectorFromString(@"performOcclusionStateUpdates")
                                             object:nil];
  return checker;
}

void dew::ScheduleOcclusionUpdateForQuitTest(id checker) {
  SEL schedule = NSSelectorFromString(@"scheduleOcclusionStateUpdates");
  if (![checker respondsToSelector:schedule]) {
    Log("occlusion quit test: no occlusion checker");
    return;
  }
  ((void (*)(id, SEL))objc_msgSend)(checker, schedule);
  Log("occlusion quit test: asked for an occlusion update after CefShutdown");
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
  // Still scheduled: none ran (only `-performOcclusionStateUpdates` turns it off), not just none that faulted.
  SEL scheduledForTesting = NSSelectorFromString(@"occlusionStateUpdatesAreScheduledForTesting");
  if (![checker respondsToSelector:scheduledForTesting]) {
    Log("occlusion quit test: FAIL: can't tell whether an occlusion update ran (no -%s)", sel_getName(scheduledForTesting));
  } else if (((BOOL (*)(id, SEL))objc_msgSend)(checker, scheduledForTesting)) {
    Log("occlusion quit test: PASS: no occlusion update ran");
  } else {
    Log("occlusion quit test: FAIL: an occlusion update ran after CefShutdown");
  }
}

// `ScheduleChromiumOcclusionUpdate` once this pass's commit is done, once however many pages asked: the checker asks
// WindowServer for the window list (twice, 10 + 7 ms) and ran inside the frame of a page coming back (Esc out of ⌘T, any
// page switch).
static void ScheduleChromiumOcclusionUpdateAfterCommit() {
  static BOOL scheduled = NO;
  if (scheduled) {
    return;
  }
  scheduled = YES;
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, false, 2000002, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
        if (scheduled) {
          scheduled = NO;
          ScheduleChromiumOcclusionUpdate();
        }
      });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (void)hostViewWindowChanged {
  NSWindow* prevHost = _lastHostWindow;
  NSWindow* host = _hostView.window;
  const BOOL wasEverShown = _everShownInWindow;
  const BOOL hasReparentedContents = (_webContentsView && _webContentsView.superview == _container);
  if (prevHost && prevHost != host && hasReparentedContents &&
      (prevHost.occlusionState & NSWindowOcclusionStateVisible) != 0) {
    objc_setAssociatedObject(prevHost, &kHostWindowLastVisiblePageAt, @(DewUptime()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  _lastHostWindow = host;
  if (host) {
    InstallOcclusionCheckerHook();
  }
  [self updateGhostVisibility];
  const BOOL immediateOcclusionScheduled = (!wasEverShown && _everShownInWindow);
  if (host) {
    if (!_active) {
      [self syncContainerFrame];
    } else if (![self shouldShowGhost]) {
      // When _active && shouldShowGhost, updateGhostVisibility already called syncGeometry.
      [self syncGeometry];
    }
  } else {
    if (_dividerResizeActive) {
      [self setDividerResizeActive:NO onReady:nil];
    }
    if (_detachedSize.width > 0) {
      [self scheduleDetachedSize];
    }
    if (_hasFocus) {
      _hasFocus = NO;
      [self.delegate browser:self didChangeFocus:NO];
    }
  }
  [self observeFirstResponder];
  if (host) {
    static dispatch_once_t occlObsOnce;
    dispatch_once(&occlObsOnce, ^{
      NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
      void (^clearWindow)(NSNotification*) = ^(NSNotification* note) {
        if ([note.object isKindOfClass:NSWindow.class]) {
          objc_setAssociatedObject(note.object, &kHostWindowLastVisiblePageAt, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
      };
      for (NSNotificationName name in @[
             NSWindowDidChangeOcclusionStateNotification, NSWindowDidBecomeKeyNotification,
             NSWindowDidResignKeyNotification, NSWindowDidMiniaturizeNotification,
             NSWindowDidDeminiaturizeNotification
           ]) {
        [nc addObserverForName:name object:nil queue:nil usingBlock:clearWindow];
      }
      void (^clearAll)(NSNotification*) = ^(NSNotification*) {
        for (NSWindow* w in NSApp.windows) {
          objc_setAssociatedObject(w, &kHostWindowLastVisiblePageAt, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
      };
      [nc addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:clearAll];
      [nc addObserverForName:NSApplicationDidUnhideNotification object:nil queue:nil usingBlock:clearAll];
      [nc addObserverForName:NSWindowDidEndLiveResizeNotification
                      object:nil
                       queue:nil
                  usingBlock:^(NSNotification* note) {
                    NSWindow* w = [note.object isKindOfClass:NSWindow.class] ? (NSWindow*)note.object : nil;
                    if (!w) {
                      return;
                    }
                    const NSTimeInterval now = DewUptime();
                    for (DewBrowser* browser in LiveBrowsers().allObjects) {
                      if (browser->_hostView.window != w || browser->_closed) {
                        continue;
                      }
                      if (browser->_topSampleWanted) {
                        // Keep full post-resize quiet margin symmetric across grow and shrink.
                        browser->_lastWidthChangeTime = MAX(browser->_lastWidthChangeTime, now);
                        [browser pumpTopSample];
                      } else {
                        [browser pumpThumbnailIfNeeded];
                      }
                    }
                  }];
      NSNotificationCenter* wnc = NSWorkspace.sharedWorkspace.notificationCenter;
      [wnc addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:nil usingBlock:clearAll];
      [wnc addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:nil usingBlock:clearAll];
    });
    const BOOL hostVisible = (host.occlusionState & NSWindowOcclusionStateVisible) != 0;
    NSNumber* lastVisibleObj = objc_getAssociatedObject(host, &kHostWindowLastVisiblePageAt);
    // Keep the 1 s TTL for non-key windows (another non-opaque Dew window could cover them without triggering
    // AppKit occlusion changes); the key window cannot be covered by another Dew window and all occlusion/key/
    // miniaturize/active/unhide/wake/space transitions clear the marker.
    const BOOL recentlyVisible =
        hostVisible && lastVisibleObj != nil &&
        (host.isKeyWindow || (DewUptime() - lastVisibleObj.doubleValue) < 1.0);
    if (hostVisible && hasReparentedContents) {
      objc_setAssociatedObject(host, &kHostWindowLastVisiblePageAt, @(DewUptime()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!recentlyVisible && !immediateOcclusionScheduled) {
      ScheduleChromiumOcclusionUpdateAfterCommit();
    }
  }
  if (_wantsFocus && host) {
    if ([host.firstResponder isKindOfClass:NSTextView.class]) {
      _wantsFocus = NO;
    } else {
      [self focusContent];
    }
  }
  if (_topSampleWanted && host && [self shouldShowGhost]) {
    [self pumpTopSample];  // a capture held through the old window's slide; held again if this window is sliding
  }
}

- (void)hostViewVisibilityChanged {
  [self updateGhostVisibility];
}

- (void)setVisible:(BOOL)visible {
  if (_active == visible) {
    return;
  }
  _active = visible;
  if (_active && _isLoading) {
    [self notify:DewStateFieldLoading];
  }
  [self updateLoadingPumpCount];
  if (_hasShownAtCreate) {
    _shownChangedSinceCreate = YES;
  }
  [self sendShownStateToFrame:nullptr];
  if (!visible && !kKeySearchOnHide) {
    // Hiding the view that has the keyboard focus makes AppKit look for the next key view over the whole window, its
    // sidebar rows included: about 28 ms of a switch on a real profile. Here the page's views have no
    // next key view while they hide, so AppKit gives the focus to the window at once. The order stays AppKit's own:
    // the page is hidden before it loses the focus, so it never draws itself unfocused on screen (taking the focus
    // first did: a focus ring or caret gone one frame before the switch). The page shown next gets the focus in the
    // switch's own focus pass (AppState.focusDisplayedPage).
    NSWindow* w = _hostView.window;
    auto inside = [&] {
      NSResponder* fr = w.firstResponder;
      return [fr isKindOfClass:NSView.class] && [(NSView*)fr isDescendantOf:_container];
    };
    if (w && inside()) {
      if (NSView* rwhv = [self renderWidgetView]) {
        InstallRWHVHooks(rwhv.class);
      }
      NSUInteger skippedBefore = g_keySearchesSkipped;
      NSView* container = _container;
      [HidingFocusedContainers() addObject:container];
      @try {
        _container.hidden = YES;
      } @finally {
        [HidingFocusedContainers() removeObjectIdenticalTo:container];  // never left behind: Tab out would stop working
      }
      BOOL askedAppKit = g_keySearchesSkipped > skippedBefore;  // AppKit asked for the next key view and got none
      BOOL windowTookIt = w.firstResponder == w;  // AppKit's own hand-over, before any of Dew's
      if (windowTookIt) {
        ++_focusReleasedOnHide;  // no view was picked for it, so no search ran
        static NSUInteger handOvers = 0;
        if (++handOvers <= 3 || handOvers % 50 == 0) {
          Log("browser %ld: hidden with the focus: the window took it, no key-view search (%lu so far%s)",
              (long)_handleIdentifier, (unsigned long)handOvers, askedAppKit ? "" : "; AppKit didn't ask");
        }
      } else if (inside()) {
        [w makeFirstResponder:nil];  // AppKit left it there: hidden by now, so the blur paints nothing
        ++_focusReleasedAfterHide;
        static NSUInteger moves = 0;
        if (++moves <= 3 || moves % 50 == 0) {
          Log("browser %ld: hidden with the focus: AppKit left it inside; Dew gave it to the window after the hide "
              "(%lu so far)", (long)_handleIdentifier, (unsigned long)moves);
        }
      }
    }
  }
  _container.hidden = !visible;
  if (!visible) {
    _wantsFocus = NO;
    _evictReloadAsked = NO;  // an evicted page's reload is asked again when it shows next
    ++_pingDeadline;  // a hidden page isn't reported; its question stays out (the answer still means it recovered)
  }
  [self updateGhostVisibility];
  if (visible && !_discarded && [self discardedElsewhere]) {
    Log("browser %ld: shown discarded by Chromium; loading it again", (long)_handleIdentifier);
    [self markDiscarded];
  }
  if (visible && _discarded) {
    [self reloadIfDiscarded];
  }
  if (visible && _pingID) {
    [self armPingDeadline];  // shown again, still unanswered: watched again (the app keeps its count of asks)
  }
  if (visible && !(_emptySpare && !_url)) {
    [self askMainRendererPIDIfUnknown];
  }
  if (visible) {
    // A page that finished loading while hidden skipped the 1.2 s post-load recapture safety net on load-end: arm it
    // now if scroll state or a post-load non-provisional top sample is still missing (handles chrome://, PDFs, images,
    // and web pages whose load finished while hidden).
    if (_loadEndAt > 0 && (!_scrollStateKnown || !_topEdgeSampled || _topEdgeProvisional || _acceptedAt < _loadEndAt)) {
      [self armLoadEndRecaptureTimerForGeneration:_documentGeneration loadEndAt:_loadEndAt];
    }
    // Shown again: measured once it has painted, unless the accepted measurement still stands (or one is due anyway).
    if (_topSampleWanted || ![self acceptedMeasurementStandsForShow]) {
      _topDynamicRefreshUnchanged = 0;
      [self requestTopSample:(!_isLoading && _topEdgeSampled) ? 0.08 : 0.35];
    } else {
      ++_topSampleReuses;
      if (!(_acceptedReusable && _topReusable)) {
        if (_hasPlayingVideo) {
          _topSampleRefreshHeldForVideo = YES;
        } else {
          const double remaining = MAX(0.5, kTopSampleDynamicRefresh - (DewUptime() - _acceptedAt));
          [self armTopSampleRefreshAfter:remaining];
        }
      }
      [self pumpThumbnailIfNeeded];
    }
  }
}

- (int)scriptsVersionAtCreate {
  return _scriptsVersionAtCreate;
}

- (void)setScriptsVersionAtCreate:(int)version {
  _scriptsVersionAtCreate = version;
}

- (int)drmWatchVersionAtCreate {
  return _drmWatchVersionAtCreate;
}

- (void)setDrmWatchVersionAtCreate:(int)version {
  _drmWatchVersionAtCreate = version;
}

// CEF 158 frame identifiers are `"<RenderProcessHostID_hex>-<LocalFrameToken>"` (`frame_util::MakeFrameIdentifier`).
// Keying synced scripts by the monotonic renderer process ID prefix guarantees exact per-process delivery:
// same-process subframes (including about:blank/srcdoc) skip redundant 105 KB copies, while every new OOPIF,
// sandboxed iframe, or crashed/respawned renderer gets a new process ID and is always synced.
static std::string ScriptsProcessKey(CefRefPtr<CefFrame> frame) {
  if (!frame) {
    return "";
  }
  const std::string fid = frame->GetIdentifier().ToString();
  const size_t dash = fid.find('-');
  if (dash == std::string::npos || dash == 0) {
    return "";
  }
  return fid.substr(0, dash);
}

- (void)noteScriptsSyncedToFrame:(CefRefPtr<CefFrame>)frame version:(int)version {
  if (_scriptsSyncedVersion != version) {
    _scriptsSyncedVersion = version;
    _scriptsSyncedProcesses.clear();
  }
  const std::string key = ScriptsProcessKey(frame);
  if (!key.empty()) {
    _scriptsSyncedProcesses.insert(key);
  }
}

- (BOOL)needsScriptsSyncForFrame:(CefRefPtr<CefFrame>)frame version:(int)version {
  if (!_foreignWindow && _scriptsVersionAtCreate >= 0 && _scriptsVersionAtCreate == version) {
    return NO;  // every renderer for this browser already received this exact script list via OnBrowserCreated extra_info
  }
  const std::string key = ScriptsProcessKey(frame);
  if (!key.empty() && _scriptsSyncedVersion == version && _scriptsSyncedProcesses.count(key) > 0) {
    return NO;  // renderer process already received this exact script version
  }
  [self noteScriptsSyncedToFrame:frame version:version];
  return YES;
}

- (BOOL)needsDrmWatchSyncForVersion:(int)version {
  return _foreignWindow || _drmWatchVersionAtCreate < 0 || _drmWatchVersionAtCreate != version;
}

- (BOOL)needsShownSync {
  return _foreignWindow || !_hasShownAtCreate || _shownChangedSinceCreate;
}

// The renderer helper holds a hidden page's window.print() until Dew shows the page (kPrintHold).
- (void)sendShownStateToFrame:(CefRefPtr<CefFrame>)frame {
  if (!_cefBrowser || _closed) {
    return;
  }
  auto send = [&](CefRefPtr<CefFrame> f) {
    if (!f || !f->IsValid()) {
      return;
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_SHOWN);
    msg->GetArgumentList()->SetBool(0, _active);
    f->SendProcessMessage(PID_RENDERER, msg);
  };
  if (frame) {
    send(frame);
    return;
  }
  std::vector<CefString> ids;
  _cefBrowser->GetFrameIdentifiers(ids);
  for (const auto& fid : ids) {
    send(_cefBrowser->GetFrameByIdentifier(fid));
  }
}

- (void)activate {
  if (_closed) {
    return;  // the engine let go of it (-browserUnregistered:): never its profile's current page again
  }
  [_engine browserActivated:self];
  _current = YES;
  if (getenv("DEW_ENGINE_SYNC_ACTIVATE")) {
    [self makeChromeLastActive];
  } else {
    [self scheduleChromeLastActive];
  }
}

- (void)resignCurrent {
  _current = NO;
}

// Defer Chromium's synthetic key become/resign activation pair past the Core Animation commit (order 2000001) so tab
// switches paint first without synchronous BrowserView::OnWidgetActivationChanged work on the foreground frame.
// Rapid switches before commit coalesce: only the page still `_current` runs it.
- (void)scheduleChromeLastActive {
  if (_chromeActivateScheduled || getenv("DEW_ENGINE_NO_ACTIVATE")) {
    return;
  }
  _chromeActivateScheduled = YES;
  __weak DewBrowser* weakSelf = self;
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
      kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, false, 2000001, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
        DewBrowser* s = weakSelf;
        if (!s) {
          return;
        }
        s->_chromeActivateScheduled = NO;
        if (s->_current && !s->_closed) {
          [s makeChromeLastActive];
        }
      });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

// Chrome derives the extension "current / lastFocused window" from the browser activation order, which
// BrowserView updates when its widget's key status changes (paint-as-active). Instead of making the ghost key
// (a real AppKit key change: flicker, blur/focus events, and a stuck key ghost if nothing re-keys the host),
// deliver the key-status change straight to the ghost's ViewsNSWindowDelegate: Chromium sees the widget
// activate and deactivate, AppKit never changes the key window.
- (void)makeChromeLastActive {
  if (getenv("DEW_ENGINE_NO_ACTIVATE")) {
    return;
  }
  NSWindow* ghost = _ghostNSWindow;
  if (!ghost || _closed) {
    return;
  }
  id delegate = ghost.delegate;
  if (![delegate respondsToSelector:@selector(windowDidBecomeKey:)] ||
      ![delegate respondsToSelector:@selector(windowDidResignKey:)]) {
    return;
  }
  NSWindow* host = _hostView.window;
  NSResponder* hostResponder = host.firstResponder;
  const BOOL pageHadFocus = host && host.isKeyWindow && [hostResponder isKindOfClass:NSView.class] &&
                            [(NSView*)hostResponder isDescendantOf:_hostView];
  // One of Dew's own fields is being edited (a rename, the address): since the activation runs after the commit, the page's
  // view is already in the window, so Chromium's focus restore would take the keys and end the edit (making the field
  // first responder again afterwards doesn't bring the edit back). The page's focus is held for these two calls: the
  // window's gate refuses it (`DewPageFocusHeld`). Chromium still activates now.
  const BOOL dewFieldEditing = [hostResponder isKindOfClass:NSTextView.class] &&
                               ![(NSView*)hostResponder isDescendantOf:_hostView];
  const BOOL heldBefore = gPageFocusHeld;
  if (dewFieldEditing) {
    gPageFocusHeld = YES;
  }
  [delegate windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:ghost]];
  [delegate windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:ghost]];
  gPageFocusHeld = heldBefore;
  // Chrome may restore focus to the page on first activation; Dew decides about focus (focusContent).
  if (host && hostResponder && host.firstResponder != hostResponder &&
      (!_wantsFocus || [hostResponder isKindOfClass:NSTextView.class])) {
    if ([hostResponder isKindOfClass:NSTextView.class]) {
      _wantsFocus = NO;
    }
    [host makeFirstResponder:hostResponder];
  }
  // When deferred post-commit activation ran after focusContent() already made the page first responder, the synthetic
  // windowDidResignKey: deactivated Chromium's widget focus while AppKit kept the same firstResponder. Re-assert Blink
  // focus so the active caret and selection highlight remain live.
  if (pageHadFocus && _cefBrowser && host.isKeyWindow && host.firstResponder == hostResponder) {
    _cefBrowser->GetHost()->SetFocus(true);
  }
}

- (void)setIgnoresMouseMoves:(BOOL)ignore {
  const BOOL changed = _ignoresMouseMoves != ignore;
  // Covered with the pointer on the page: the page hears the pointer leave, as it would if it had gone off the page,
  // so what it lit under the pointer goes out (a link, a row; Tips' card over it: the element at the card's edge
  // stayed hovered under the card). Told before the shield is up, which drops what the page is told of the pointer.
  NSView* rwhv = changed ? [self renderWidgetView] : nil;
  NSWindow* w = rwhv.window;
  const NSPoint inWindow = w ? [w convertPointFromScreen:NSEvent.mouseLocation] : NSZeroPoint;
  const BOOL pointerOnPage = w && NSPointInRect([rwhv convertPoint:inWindow fromView:nil], rwhv.visibleRect);
  if (changed && ignore && pointerOnPage) {
    NSEvent* leave = [NSEvent enterExitEventWithType:NSEventTypeMouseExited location:inWindow modifierFlags:NSEvent.modifierFlags
                                           timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil
                                         eventNumber:0 trackingNumber:0 userData:NULL];
    [rwhv mouseExited:leave];
  }
  _ignoresMouseMoves = ignore;
  [self instrumentRenderWidgetView];
  if (!changed || !w) {
    return;
  }
  // The page's cursor rect goes while it's covered and comes back after (the `resetCursorRects` hook); its own pointer
  // follows on the next move over it.
  [w invalidateCursorRectsForView:rwhv];
  // Covered under a still pointer: the page's pointer (one it hid too) gives way to the arrow at once, not on the next
  // move; what covers it sets its own from there.
  if (ignore && w.isKeyWindow && pointerOnPage) {
    [NSCursor.arrowCursor set];
  }
}

// Root cause of "the host resized but the page kept its old size" (E2E render, mini-window move):
// after the reparented WebContentsViewCocoa is resized, its RenderWidgetHostViewCocoa can keep the previous size
// (measured: wcv 1100x760, RWHV {{0,58},{1184,702}}) — Chromium sizes the RWHV from its own model of the contents
// bounds, which can be applied before/after our geometry change in either order. The page size follows the RWHV,
// so it stayed stale until the next resize. We own the reparented wcv: its RWHV always fills it (except for
// auto-resizing extension popups, whose size Chromium picks). Checked after every geometry change and whenever
// either view's frame changes (coalesced to the next run-loop turn).
- (void)enforceContentFill {
  if (_closed || _autoResize || !_webContentsView) {
    return;
  }
  NSRect bounds = _webContentsView.bounds;
  for (NSView* sub in _webContentsView.subviews) {
    if ([NSStringFromClass(sub.class) isEqualToString:@"RenderWidgetHostViewCocoa"] && !NSEqualRects(sub.frame, bounds)) {
      _fillCorrections++;
      if (_fillCorrections <= 3 || _fillCorrections % 50 == 0) {
        Log("browser %ld: RWHV %s != web contents %s; resizing (correction %ld)", (long)_handleIdentifier,
            NSStringFromRect(sub.frame).UTF8String, NSStringFromRect(bounds).UTF8String, (long)_fillCorrections);
      }
      sub.frame = bounds;
    }
  }
}

- (void)scheduleContentFill {
  if (_fillScheduled) {
    return;
  }
  _fillScheduled = YES;
  __weak DewBrowser* weakSelf = self;
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
    DewBrowser* s = weakSelf;
    if (s) {
      s->_fillScheduled = NO;
      [s enforceContentFill];
    }
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (void)observeContentFrames {
  NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
  for (id o in _fillObservers) {
    [nc removeObserver:o];
  }
  _fillObservers = [NSMutableArray array];
  __weak DewBrowser* weakSelf = self;
  NSMutableArray* views = [NSMutableArray array];
  if (_webContentsView) {
    [views addObject:_webContentsView];
  }
  if (NSView* rwhv = [self renderWidgetView]) {
    [views addObject:rwhv];
  }
  for (NSView* v in views) {
    v.postsFrameChangedNotifications = YES;
    [_fillObservers addObject:[nc addObserverForName:NSViewFrameDidChangeNotification
                                              object:v
                                               queue:nil
                                          usingBlock:^(NSNotification* n) {
                                            DewBrowser* s = weakSelf;
                                            [s scheduleContentFill];
                                            if (s && n.object == s->_webContentsView) {
                                              [s followForeignLayout];
                                            }
                                          }]];
  }
}

- (void)instrumentRenderWidgetView {
  [self observeContentFrames];
  [self scheduleContentFill];
  NSView* rwhv = [self renderWidgetView];
  if (!rwhv) {
    return;
  }
  if (!objc_getAssociatedObject(rwhv, kRWHVOwnerKey)) {
    DewWeakBox* box = [DewWeakBox new];
    box.value = self;
    objc_setAssociatedObject(rwhv, kRWHVOwnerKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    InstallRWHVHooks(rwhv.class);
  }
}

// MARK: Focus

- (NSView*)renderWidgetView {
  return FindSubviewOfClass(_webContentsView, @"RenderWidgetHostViewCocoa", 0);
}

- (BOOL)pressReachesEngineOnView:(NSView*)view {
  Class rwhv = NSClassFromString(@"RenderWidgetHostViewCocoa");
  for (NSView* v = view; v && v != _hostView; v = v.superview) {
    if (rwhv && [v isKindOfClass:rwhv]) {
      return !v.isHiddenOrHasHiddenAncestor;
    }
  }
  return NO;
}

- (void)focusContent {
  NSWindow* w = _hostView.window;
  NSView* rwhv = [self renderWidgetView];
  if (!w || !rwhv || !_active) {
    _wantsFocus = YES;
    return;
  }
  _wantsFocus = NO;
  if (w.firstResponder != rwhv) {
    [w makeFirstResponder:rwhv];
  }
}

static const void* kFirstResponderContext = &kFirstResponderContext;

- (void)observeFirstResponder {
  static NSMapTable* observed = [NSMapTable weakToWeakObjectsMapTable];
  // A closed browser observes nothing, wherever its host view goes: the window would keep (unretained) a browser the
  // app lets go.
  NSWindow* target = _closed ? nil : _hostView.window;
  NSWindow* old = [observed objectForKey:self];
  if (old == target && (target || !_hostOcclusionObserver)) {
    return;
  }
  if (old) {
    @try {
      [old removeObserver:self forKeyPath:@"firstResponder" context:(void*)kFirstResponderContext];
    } @catch (NSException*) {
    }
    [observed removeObjectForKey:self];
  }
  if (target) {
    [target addObserver:self forKeyPath:@"firstResponder" options:0 context:(void*)kFirstResponderContext];
    [observed setObject:target forKey:self];
  }
  // Host window ordered in / out, minimized, restored: occlusion changes with each (see -shouldShowGhost).
  for (id o in (NSArray*)_hostOcclusionObserver) {
    [NSNotificationCenter.defaultCenter removeObserver:o];
  }
  _hostOcclusionObserver = nil;
  if (NSWindow* w = target) {
    __weak DewBrowser* weakSelf = self;
    NSMutableArray* observers = [NSMutableArray array];
    for (NSNotificationName name in @[ NSWindowDidChangeOcclusionStateNotification, NSWindowDidBecomeKeyNotification,
                                       NSWindowDidBecomeMainNotification, NSWindowDidDeminiaturizeNotification,
                                       @"DewHostWindowShown" ]) {
      [observers addObject:[NSNotificationCenter.defaultCenter addObserverForName:name
                                                                           object:w
                                                                            queue:nil
                                                                       usingBlock:^(NSNotification*) {
                                                                         [weakSelf updateGhostVisibility];
                                                                       }]];
    }
    _hostOcclusionObserver = observers;
  }
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context {
  if (context != kFirstResponderContext) {
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    return;
  }
  NSResponder* fr = [(NSWindow*)object firstResponder];
  BOOL focused = [fr isKindOfClass:NSView.class] && [(NSView*)fr isDescendantOf:_hostView];
  if (focused != _hasFocus) {
    _hasFocus = focused;
    [self.delegate browser:self didChangeFocus:focused];
  }
}

- (void)onGotFocus {
}

- (void)onTakeFocus:(BOOL)next {
  NSWindow* w = _hostView.window;
  if (w && [w.firstResponder isKindOfClass:NSView.class] && [(NSView*)w.firstResponder isDescendantOf:_hostView]) {
    if (next) {
      [w selectKeyViewFollowingView:_hostView];
    } else {
      [w selectKeyViewPrecedingView:_hostView];
    }
  }
}

- (BOOL)onSetFocusFromSource:(int)source {
  // Pages (navigation/system focus) must not steal focus from Dew UI: only allow when the page already
  // has keyboard focus or the app asked for it.
  if (source == FOCUS_SOURCE_NAVIGATION || source == FOCUS_SOURCE_SYSTEM) {
    return !(_hasFocus || _wantsFocus);
  }
  return NO;
}

// MARK: Lifecycle callbacks

- (void)onAfterCreated:(CefRefPtr<CefBrowser>)browser {
  if (_cefBrowser) {
    return;
  }
  _cefBrowser = browser;
  Log("browser %ld created as cef %d in %.1f ms", (long)_handleIdentifier, browser->GetIdentifier(), NowMs() - _createdAtMs);
  if (_devToolsEventHandler || _devToolsPersistent || !_routedSessions->Empty()) {
    [self registerDevToolsObserver];
  }
  [_engine browserCreated:self];
  if (NSURL* openerURL = self.loginPopupOpenerURL) {
    dew::WatchLoginPopup(browser->GetIdentifier(), openerURL);
  }
  [self runAfterCreate];
  if (_pendingClose) {
    [self close:_pendingCloseForce];
    return;
  }
  // A popup / new tab opened by a Chrome-created tab (its opener lives in a Chrome window, not a CefBrowserView): CEF
  // never calls OnPopupBrowserViewCreated for it and shows it in Chrome's default window instead (a visible raw Chrome
  // window, no sub-page). Adopt that window like a Chrome-created tab and hand the child to the opener's delegate like
  // any other popup.
  DewBrowser* opener = self.opener;
  if (opener && !_browserView && !_ghostWindow && ![opener isViewsHosted]) {
    Log("browser %ld: popup of Chrome-created browser %ld → adopting its Chrome window", (long)_handleIdentifier,
        (long)opener.handleIdentifier);
    NSMutableSet* existing = [NSMutableSet set];
    for (NSWindow* w in NSApp.windows) {
      [existing addObject:[NSValue valueWithNonretainedObject:w]];
    }
    _popupWindowsBefore = existing;
    _popupAwaitSinceMs = NowMs();
    [self beginForeignWindowAdoption];
    __weak DewBrowser* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      DewBrowser* child = weakSelf;
      if (child && !child.isClosed) {
        [opener popupChildReady:child];
      }
    });
  }
}

- (void)runAfterCreate {
  // Whether Dew shows the page, for frames that attached before this browser was bound (the print hold).
  [self sendShownStateToFrame:nullptr];
  NSArray* ops = [_afterCreate copy];
  [_afterCreate removeAllObjects];
  for (void (^op)(void) in ops) {
    op();
  }
}

- (void)watchAsLoginPopupOpenedFrom:(NSURL*)openerURL {
  if (!openerURL || self.loginPopupOpenerURL || _closed) {
    return;
  }
  self.loginPopupOpenerURL = openerURL;
  DewEngineCore* engine = _engine;
  if (engine.supportsThirdPartyCookiesPerSite) {
    NSMutableSet<NSString*>* prior = [NSMutableSet set];
    for (DewStorageAccessGrant* g in [engine storageAccessGrantsOnSite:openerURL profile:_profileKind profileID:_profileIdentifier]) {
      [prior addObject:g.site];
    }
    _loginPopupPriorGrants = prior;
  }
  if (_cefBrowser) {
    dew::WatchLoginPopup(_cefBrowser->GetIdentifier(), openerURL);  // else -onAfterCreated: arms it
  }
}

- (void)whenCreated:(void (^)(void))op {
  // A closed browser is never created again: the op runs now, finds no browser and answers its caller (an evaluate,
  // a DevTools call) instead of waiting for good.
  if (_cefBrowser || _closed) {
    op();
  } else {
    [_afterCreate addObject:op];
  }
}

- (BOOL)onDoClose {
  return NO;
}

- (void)onBeforeClose {
  if (_closed) {
    return;
  }
  [self setPopupsInPage:NO];
  [self failPageContent];
  [self failLangSamples];
  [self failFieldScriptInstalls];
  [self failPasswordQueries];
  [self clearFieldTokenBindings];
  [self stopPageWidthFitObservation];
  DewEndChromeExtensionPromptsOfBrowser(self.cefIdentifier);  // before _closed: the id is still the page's
  [self endLoginPopupGrants];
  _closed = YES;
  [self updateLoadingPumpCount];
  _pendingInitialURL = nil;
  _pendingFaviconURL = nil;
  ++_faviconFetchGen;
  Log("browser %ld closed (requestedByApp=%d)", (long)_handleIdentifier, _closeRequestedByApp);
  _pingID = 0;
  ++_pingDeadline;
  _cefHangCallback = nullptr;
  for (DewPermissionRequest* r in _pendingPermissions) {
    [r dismissFromEngine];
  }
  [_pendingPermissions removeAllObjects];
  [self cancelPendingJSDialog];
  for (DewPromptRequest* r in _pendingMediaPrompts.allObjects) {
    [r cancel];
  }
  [_pendingMediaPrompts removeAllObjects];
  if (_loadEndRecaptureTimer) {
    dispatch_source_cancel(_loadEndRecaptureTimer);
    _loadEndRecaptureTimer = nil;
  }
  if (_canvasColorTimer) {
    dispatch_source_cancel(_canvasColorTimer);
    _canvasColorTimer = nil;
  }
  if (_topDirtyTimer) {
    dispatch_source_cancel(_topDirtyTimer);
    _topDirtyTimer = nil;
  }
  if (_dividerResizeActive) {
    _dividerResizeActive = NO;
    g_activeDividerResizes = MAX(0, g_activeDividerResizes - 1);
  }
  _dividerResizeInFlight = NO;
  _dividerResizePending = NO;
  _dividerResizeReady = nil;
  ++_dividerResizeSeq;
  [self cancelDividerResizeTimer];
  for (auto& it : _devToolsTimers) {
    dispatch_source_cancel(it.second);
  }
  _devToolsTimers.clear();
  for (auto& it : _devToolsCallbacks) {
    it.second(false, "{\"message\":\"browser closed\"}");
  }
  _devToolsCallbacks.clear();
  ++_devToolsDetachGen;
  _devToolsRegistration = nullptr;
  _lastPictureData = nil;
  _lastPictureURL = nil;
  _lastPictureAt = 0;
  _thumbnailNeeded = NO;
  _routedSessions->Clear();
  [_routedSessionHandlers removeAllObjects];
  [self observeFirstResponder];  // closed: stops observing the window it observed (first responder, occlusion)
  for (id o in _fillObservers) {
    [NSNotificationCenter.defaultCenter removeObserver:o];
  }
  _fillObservers = nil;
  [self detachGhostFromParent];
  [_compositorView removeFromSuperview];
  [_webContentsView removeFromSuperview];
  _compositorView = nil;
  _webContentsView = nil;
  _cefBrowser = nullptr;
  _browserView = nullptr;
  // The handle may outlive the browser (the app releases it later): don't keep its profile alive (a private page's
  // off-the-record context is released once its last browser closed).
  _requestContext = nullptr;
  for (auto& it : _pendingPopups) {
    [it.second.child close:YES];
  }
  _pendingPopups.clear();
  // Asked before the browser was ever created (closed while being made, an aborted popup): answered now, with no browser.
  [self runAfterCreate];
  // Patch 0041: debounce a browser-process memory reclaim (PartitionAlloc superpages, Skia caches, malloc zones)
  // 500 ms after tab-close bursts settle. If a ghost CefWindow straggler needs force-closing at 1.0 s, debounce one
  // follow-up reclaim 500 ms later so straggler RAM returns without running redundant reclaims on normal 1-tab closes.
  // Never run during or after engine shutdown (`CefShutdown`).
  static uint64_t g_reclaim_gen = 0;
  void (^scheduleDebouncedReclaim)(void) = ^{
    if (dew::EngineIsShuttingDown()) {
      return;
    }
    const uint64_t gen = ++g_reclaim_gen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
      if (g_reclaim_gen == gen && !dew::EngineIsShuttingDown()) {
        dew::ReclaimBrowserMemoryIfSupported();
        malloc_zone_pressure_relief(nullptr, 0);
      }
    });
  };
  scheduleDebouncedReclaim();
  // The ghost CefWindow (and the Chrome Browser it hosts) normally closes with the browser; some never do (measured:
  // 37 of 120 after a stress run), leaking a Browser + compositor each. Close stragglers explicitly.
  CefRefPtr<CefWindow> ghost = _ghostWindow;
  if (ghost) {
    const long handleId = (long)_handleIdentifier;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (!ghost->IsClosed()) {
        Log("browser %ld: ghost window still open 1 s after close; closing it", handleId);
        ghost->Close();
        scheduleDebouncedReclaim();
      }
    });
  } else if (_foreignWindow && _ghostNSWindow) {
    NSWindow* foreignGhost = _ghostNSWindow;
    objc_setAssociatedObject(foreignGhost, kGhostOwnerKey, nil, OBJC_ASSOCIATION_ASSIGN);
    _ghostNSWindow = nil;
    __weak NSWindow* weakForeign = foreignGhost;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      NSWindow* w = weakForeign;
      if (w && w.isVisible) {
        [w orderOut:nil];
      }
    });
  }
  id<DewBrowserDelegate> delegate = self.delegate;
  if (!_closeRequestedByApp) {
    [delegate browserDidRequestClose:self];
  }
  [delegate browserDidClose:self];
  [_engine unregisterBrowser:self];
}

// MARK: Navigation API

- (void)loadURL:(NSURL*)url {
  if (!url) {
    return;
  }
  if (_active) {
    DewPumpNoteFastLoadBurst();  // a visible navigation starts: fast burst + busy bound (DewPumpBound.h)
    DewPumpNotePendingNavigation();
  }
  url = WithStandIn(url);
  _url = url;
  _chromeMadeFirstPage = NO;
  [self clearError];
  [self endDiscard];
  // Before createWithURL: has built the CefBrowserView (e.g. deferred creation, async profile init, or afterCommit),
  // feed the URL straight into CefBrowserView::CreateBrowserView instead of loading about:blank and issuing a second nav.
  if (!_cefBrowser && !_browserView && !_closed && !_foreignWindow) {
    _pendingInitialURL = url;
    if (_deferredCreate) {
      void (^create)(void) = _deferredCreate;
      _deferredCreate = nil;
      create();
    }
    return;
  }
  __weak DewBrowser* weakSelf = self;
  [self whenCreated:^{
    DewBrowser* s = weakSelf;
    if (s && s->_cefBrowser) {
      s->_cefBrowser->GetMainFrame()->LoadURL(ToStd(url.absoluteString));
    }
  }];
}

- (void)goBack {
  DewPumpNoteFastLoadBurst();  // a navigation starts: fast burst + busy bound (DewPumpBound.h)
  [self clearError];
  [self endDiscard];
  if (_cefBrowser) {
    _cefBrowser->GoBack();
  }
}

- (void)goForward {
  DewPumpNoteFastLoadBurst();  // a navigation starts: fast burst + busy bound (DewPumpBound.h)
  [self clearError];
  [self endDiscard];
  if (_cefBrowser) {
    _cefBrowser->GoForward();
  }
}

- (void)goToHistoryOffset:(NSInteger)offset {
  if (offset == 0) {
    [self reloadIgnoringCache:NO];
    return;
  }
  if (offset == -1) {
    [self goBack];
    return;
  }
  if (offset == 1) {
    [self goForward];
    return;
  }
  __weak DewBrowser* weakSelf = self;
  [self executeDevToolsMethod:@"Page.getNavigationHistory"
                   paramsJSON:nil
                   completion:^(NSString* json, NSString* error) {
                     DewBrowser* s = weakSelf;
                     if (!s || !json) {
                       return;
                     }
                     NSDictionary* d = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                                       options:0
                                                                         error:nil];
                     NSInteger current = [d[@"currentIndex"] integerValue];
                     NSArray* entries = d[@"entries"];
                     NSInteger target = current + offset;
                     if (target < 0 || target >= (NSInteger)entries.count) {
                       return;
                     }
                     NSString* params = [NSString stringWithFormat:@"{\"entryId\":%@}", entries[target][@"id"]];
                     [s clearError];
                     [s endDiscard];
                     [s executeDevToolsMethod:@"Page.navigateToHistoryEntry"
                                   paramsJSON:params
                                   completion:^(NSString*, NSString*){
                                   }];
                   }];
}

- (NSInteger)executeJavaScript:(NSString*)script inFramesMatching:(BOOL (^)(NSURL*))match {
  if (!_cefBrowser || _discarded || !match) {
    return 0;
  }
  std::vector<CefString> ids;
  _cefBrowser->GetFrameIdentifiers(ids);
  NSInteger sent = 0;
  const CefString code = ToStd(script ?: @"");
  for (const auto& fid : ids) {
    CefRefPtr<CefFrame> f = _cefBrowser->GetFrameByIdentifier(fid);
    if (!f || !f->IsValid()) {
      continue;
    }
    NSURL* url = ToURL(f->GetURL());
    if (!url || !match(url)) {
      continue;
    }
    f->ExecuteJavaScript(code, "", 0);
    ++sent;
  }
  return sent;
}

- (void)rendererProcessIDsWithCompletion:(void (^)(NSArray<NSNumber*>*))completion {
  std::vector<CefString> ids;
  if (_cefBrowser && !_discarded) {
    _cefBrowser->GetFrameIdentifiers(ids);
  }
  if (ids.empty()) {
    completion(@[]);
    return;
  }
  // Fast path: a single-frame page whose main renderer PID is already verified for its current main frame answers
  // synchronously (matching the empty-ids path above) without waking the renderer with a DEW_MSG_PROCESS round-trip
  // or arming a 0.5 s timeout timer.
  if (ids.size() == 1) {
    const int cachedPID = [self currentMainRendererPID];
    if (cachedPID > 1) {
      completion(@[ @(cachedPID) ]);
      return;
    }
  }
  const int query = ++_nextProcessQuery;
  ProcessQuery& q = _processQueries[query];
  q.completion = completion;
  std::map<std::string, int> kept;
  for (const auto& fid : ids) {
    CefRefPtr<CefFrame> f = _cefBrowser->GetFrameByIdentifier(fid);
    if (!f || !f->IsValid()) {
      continue;
    }
    const std::string frameID = fid.ToString();
    if (auto known = _framePIDs.find(frameID); known != _framePIDs.end()) {
      kept.insert(*known);
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_PROCESS);
    msg->GetArgumentList()->SetInt(0, query);
    f->SendProcessMessage(PID_RENDERER, msg);
    q.asked.push_back(frameID);
    ++q.pending;
  }
  _framePIDs = std::move(kept);
  if (q.pending == 0) {
    [self finishProcessQuery:query];
    return;
  }
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf finishProcessQuery:query];
  });
}

- (void)finishProcessQuery:(int)query {
  auto it = _processQueries.find(query);
  if (it == _processQueries.end()) {
    return;
  }
  // A renderer whose main thread is busy answers nothing in time, and it's the one most worth naming: a frame asked
  // that didn't answer counts with its last answer (`_framePIDs`), and the main frame's renderer whenever it's known
  // for the current main frame.
  std::set<int> found = it->second.pids;
  for (const auto& frameID : it->second.asked) {
    if (it->second.answered.count(frameID)) {
      continue;
    }
    if (auto known = _framePIDs.find(frameID); known != _framePIDs.end()) {
      found.insert(known->second);
    }
  }
  const int mainPID = [self currentMainRendererPID];
  if (mainPID > 1) {
    found.insert(mainPID);
  }
  NSMutableArray<NSNumber*>* pids = [NSMutableArray array];
  for (int pid : found) {
    [pids addObject:@(pid)];
  }
  void (^completion)(NSArray<NSNumber*>*) = it->second.completion;
  _processQueries.erase(it);
  if (completion) {
    completion(pids);
  }
}

- (void)sampleLanguageTextWithCompletion:(void (^)(NSString* _Nullable))completion {
  if (!completion) {
    return;
  }
  CefRefPtr<CefFrame> main = (!_closed && !_discarded && _cefBrowser) ? _cefBrowser->GetMainFrame() : nullptr;
  if (!main || !main->IsValid()) {
    completion(nil);
    return;
  }
  const int query = ++_nextLangSampleQuery;
  _langSampleQueries[query] = [completion copy];
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_LANG_SAMPLE);
  msg->GetArgumentList()->SetInt(0, query);
  main->SendProcessMessage(PID_RENDERER, msg);
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf finishLangSampleQuery:query text:nil];
  });
}

- (void)finishLangSampleQuery:(int)query text:(NSString* _Nullable)text {
  auto it = _langSampleQueries.find(query);
  if (it == _langSampleQueries.end()) {
    return;
  }
  void (^completion)(NSString* _Nullable) = it->second;
  _langSampleQueries.erase(it);
  if (completion) {
    completion(text);
  }
}

- (void)failLangSamples {
  if (_langSampleQueries.empty()) {
    return;
  }
  auto pending = std::move(_langSampleQueries);
  _langSampleQueries.clear();
  for (auto& kv : pending) {
    if (kv.second) {
      kv.second(nil);
    }
  }
}

- (void)installFieldScript:(NSString*)name
               preludeName:(NSString*)preludeName
             preludeSource:(NSString*)preludeSource
                    source:(NSString*)source
                completion:(void (^)(void))completion {
  if (!completion) {
    return;
  }
  CefRefPtr<CefFrame> main = (!_closed && !_discarded && _cefBrowser) ? _cefBrowser->GetMainFrame() : nullptr;
  if (!main || !main->IsValid()) {
    completion();
    return;
  }
  const int query = ++_nextFieldScriptQuery;
  _fieldScriptQueries[query] = [completion copy];
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_INSTALL_FIELD_SCRIPT);
  CefRefPtr<CefListValue> args = msg->GetArgumentList();
  args->SetInt(0, query);
  args->SetString(1, name ? name.UTF8String : "");
  args->SetString(2, preludeName ? preludeName.UTF8String : "");
  args->SetString(3, preludeSource ? preludeSource.UTF8String : "");
  args->SetString(4, source ? source.UTF8String : "");
  main->SendProcessMessage(PID_RENDERER, msg);
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf finishFieldScriptInstall:query];
  });
}

- (void)finishFieldScriptInstall:(int)query {
  auto it = _fieldScriptQueries.find(query);
  if (it == _fieldScriptQueries.end()) {
    return;
  }
  void (^completion)(void) = it->second;
  _fieldScriptQueries.erase(it);
  if (completion) {
    completion();
  }
}

- (void)failFieldScriptInstalls {
  if (_fieldScriptQueries.empty()) {
    return;
  }
  auto pending = std::move(_fieldScriptQueries);
  _fieldScriptQueries.clear();
  for (auto& kv : pending) {
    if (kv.second) {
      kv.second();
    }
  }
}

static BOOL DewExtractStrictUTF8(NSString* s, std::string* out) {
  if (!s || !out) {
    return NO;
  }
  NSData* data = [s dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) {
    return NO;
  }
  out->assign(static_cast<const char*>(data.bytes), data.length);
  return YES;
}

static BOOL DewIsValidPasswordToken(const std::string& token) {
  if (token.size() < 8 || token.size() > 32) {
    return NO;
  }
  for (unsigned char c : token) {
    if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) {
      return NO;
    }
  }
  return YES;
}

static BOOL DewIsValidHexNonce(const std::string& nonce) {
  if (nonce.size() != 32) {
    return NO;
  }
  for (unsigned char c : nonce) {
    if (!((c >= 'a' && c <= 'f') || (c >= '0' && c <= '9'))) {
      return NO;
    }
  }
  return YES;
}

static BOOL DewIsFiniteNumber(id val, double minVal, double maxVal) {
  if (![val isKindOfClass:[NSNumber class]]) {
    return NO;
  }
  if (CFGetTypeID((__bridge CFTypeRef)val) == CFBooleanGetTypeID()) {
    return NO;
  }
  const double d = [(NSNumber*)val doubleValue];
  return std::isfinite(d) && d >= minVal && d <= maxVal;
}

static BOOL DewIsValidFieldRect(id val) {
  if (![val isKindOfClass:[NSDictionary class]]) {
    return NO;
  }
  NSDictionary* rect = (NSDictionary*)val;
  return DewIsFiniteNumber(rect[@"x"], -100000.0, 100000.0) &&
         DewIsFiniteNumber(rect[@"y"], -100000.0, 100000.0) &&
         DewIsFiniteNumber(rect[@"width"], 0.0, 100000.0) &&
         DewIsFiniteNumber(rect[@"height"], 0.0, 100000.0);
}

static NSSet<NSString*>* DewAutofillCardFieldTypes(void) {
  static NSSet<NSString*>* s = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    s = [NSSet setWithArray:@[
      @"cc-name", @"cc-given-name", @"cc-family-name", @"cc-number",
      @"cc-exp", @"cc-exp-month", @"cc-exp-year", @"cc-type"
    ]];
  });
  return s;
}

static NSSet<NSString*>* DewAutofillAddressFieldTypes(void) {
  static NSSet<NSString*>* s = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    s = [NSSet setWithArray:@[
      @"name", @"honorific-prefix", @"given-name", @"additional-name", @"family-name",
      @"given-name-phonetic", @"family-name-phonetic", @"email",
      @"tel", @"tel-country-code", @"tel-area-code", @"tel-national",
      @"tel-local", @"tel-local-prefix", @"tel-local-suffix", @"tel-extension",
      @"organization", @"street-address", @"address-line1", @"address-line2", @"address-line3",
      @"street-name", @"house-number", @"apartment", @"address-level1", @"address-level2",
      @"address-level3", @"postal-code", @"country", @"landmark"
    ]];
  });
  return s;
}

static BOOL DewIsValidPositiveFieldId(id value) {
  if (![value isKindOfClass:[NSNumber class]]) {
    return NO;
  }
  NSNumber* num = (NSNumber*)value;
  if (CFGetTypeID((__bridge CFTypeRef)num) == CFBooleanGetTypeID()) {
    return NO;
  }
  const double v = num.doubleValue;
  return isfinite(v) && v >= 1.0 && v <= (double)INT32_MAX && floor(v) == v;
}

static BOOL DewIsValidPasswordMessage(NSDictionary* dict, NSString* type) {
  if ([type isEqualToString:@"fields"]) {
    return DewIsValidPositiveFieldId(dict[@"fieldId"]);
  }
  if ([type isEqualToString:@"hide"] || [type isEqualToString:@"blur"] || [type isEqualToString:@"reset"]) {
    return YES;
  }
  if ([type isEqualToString:@"focus"]) {
    NSString* field = [dict[@"field"] isKindOfClass:[NSString class]] ? dict[@"field"] : nil;
    if (!([field isEqualToString:@"username"] || [field isEqualToString:@"password"] ||
          [field isEqualToString:@"code"])) {
      return NO;
    }
    return DewIsValidPositiveFieldId(dict[@"fieldId"]) &&
           DewIsValidFieldRect(dict[@"rect"]) && DewIsFiniteNumber(dict[@"dpr"], 0.25, 16.0);
  }
  if ([type isEqualToString:@"key"]) {
    NSString* k = [dict[@"key"] isKindOfClass:[NSString class]] ? dict[@"key"] : nil;
    return [k isEqualToString:@"up"] || [k isEqualToString:@"down"] ||
           [k isEqualToString:@"enter"] || [k isEqualToString:@"escape"];
  }
  if ([type isEqualToString:@"submit"]) {
    NSString* u = [dict[@"username"] isKindOfClass:[NSString class]] ? dict[@"username"] : nil;
    NSString* p = [dict[@"password"] isKindOfClass:[NSString class]] ? dict[@"password"] : nil;
    return u != nil && u.length <= 512 && p.length > 0 && p.length <= 1024;
  }
  if ([type isEqualToString:@"username"]) {
    NSString* u = [dict[@"username"] isKindOfClass:[NSString class]] ? dict[@"username"] : nil;
    return u.length > 0 && u.length <= 512;
  }
  if ([type isEqualToString:@"offset"]) {
    return DewIsFiniteNumber(dict[@"x"], -100000.0, 100000.0) &&
           DewIsFiniteNumber(dict[@"y"], -100000.0, 100000.0);
  }
  return NO;
}

static BOOL DewIsValidAutofillMessage(NSDictionary* dict, NSString* type) {
  if ([type isEqualToString:@"hide"] || [type isEqualToString:@"blur"] || [type isEqualToString:@"reset"]) {
    return YES;
  }
  if ([type isEqualToString:@"focus"]) {
    NSString* kind = [dict[@"kind"] isKindOfClass:[NSString class]] ? dict[@"kind"] : nil;
    NSString* field = [dict[@"field"] isKindOfClass:[NSString class]] ? dict[@"field"] : nil;
    if (!field.length) {
      return NO;
    }
    const BOOL kindOk =
        ([kind isEqualToString:@"address"] && [DewAutofillAddressFieldTypes() containsObject:field]) ||
        ([kind isEqualToString:@"card"] && [DewAutofillCardFieldTypes() containsObject:field]);
    return kindOk && DewIsValidPositiveFieldId(dict[@"fieldId"]) &&
           DewIsValidFieldRect(dict[@"rect"]) && DewIsFiniteNumber(dict[@"dpr"], 0.25, 16.0);
  }
  if ([type isEqualToString:@"cardFrame"]) {
    NSArray* types = [dict[@"types"] isKindOfClass:[NSArray class]] ? dict[@"types"] : nil;
    if (!types || types.count > 16) {
      return NO;
    }
    NSSet<NSString*>* allowed = DewAutofillCardFieldTypes();
    for (id item in types) {
      if (![item isKindOfClass:[NSString class]] || ![allowed containsObject:(NSString*)item]) {
        return NO;
      }
    }
    return YES;
  }
  if ([type isEqualToString:@"submit"]) {
    NSString* kind = [dict[@"kind"] isKindOfClass:[NSString class]] ? dict[@"kind"] : nil;
    if ([kind isEqualToString:@"card"]) {
      NSDictionary* card = [dict[@"card"] isKindOfClass:[NSDictionary class]] ? dict[@"card"] : nil;
      NSString* num = [card[@"number"] isKindOfClass:[NSString class]] ? card[@"number"] : nil;
      if (!num.length || num.length > 19) {
        return NO;
      }
      id nameVal = card[@"name"];
      if (nameVal && (![nameVal isKindOfClass:[NSString class]] || ((NSString*)nameVal).length > 128)) {
        return NO;
      }
      return YES;
    }
    if ([kind isEqualToString:@"address"]) {
      NSDictionary* addr = [dict[@"address"] isKindOfClass:[NSDictionary class]] ? dict[@"address"] : nil;
      return addr != nil;
    }
    return NO;
  }
  if ([type isEqualToString:@"offset"]) {
    return DewIsFiniteNumber(dict[@"x"], -100000.0, 100000.0) &&
           DewIsFiniteNumber(dict[@"y"], -100000.0, 100000.0);
  }
  return NO;
}

static NSString* DewOriginStringFromURL(NSURL* url) {
  if (!url.scheme.length || !url.host.length) {
    return nil;
  }
  NSString* scheme = url.scheme.lowercaseString;
  if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) {
    return nil;
  }
  NSString* host = url.host.lowercaseString;
  if ([host containsString:@":"] && ![host hasPrefix:@"["]) {
    host = [NSString stringWithFormat:@"[%@]", host];
  }
  NSNumber* port = url.port;
  if (port) {
    const int p = port.intValue;
    const BOOL isDefault = ([scheme isEqualToString:@"http"] && p == 80) || ([scheme isEqualToString:@"https"] && p == 443);
    if (!isDefault) {
      return [NSString stringWithFormat:@"%@://%@:%d", scheme, host, p];
    }
  }
  return [NSString stringWithFormat:@"%@://%@", scheme, host];
}

static BOOL DewIsAboutBlankOrSrcdocURL(const std::string& raw) {
  return raw.empty() || raw == "about:srcdoc" || raw.rfind("about:srcdoc#", 0) == 0 ||
         raw.rfind("about:srcdoc?", 0) == 0 || raw == "about:blank" ||
         raw.rfind("about:blank#", 0) == 0 || raw.rfind("about:blank?", 0) == 0;
}

static NSString* DewOriginStringForFrame(CefRefPtr<CefFrame> frame) {
  for (CefRefPtr<CefFrame> cur = frame; cur && cur->IsValid(); cur = cur->GetParent()) {
    const std::string raw = cur->GetURL().ToString();
    if (DewIsAboutBlankOrSrcdocURL(raw)) {
      if (cur->IsMain()) {
        break;
      }
      continue;
    }
    NSString* origin = DewOriginStringFromURL(ToURL(raw));
    if (origin.length > 0) {
      return origin;
    }
    break;
  }
  return nil;
}

- (void)clearFieldTokenBindings {
  _passwordTokenFrames.clear();
  _passwordFrameTokens.clear();
  _autofillTokenFrames.clear();
  _autofillFrameTokens.clear();
  [self failAutofillQueries];
}

- (void)retireFieldToken:(const std::string&)tok expectedFrameId:(const std::string&)frameId isPasswords:(BOOL)isPasswords {
  auto& tokenMap = isPasswords ? _passwordTokenFrames : _autofillTokenFrames;
  auto& frameMap = isPasswords ? _passwordFrameTokens : _autofillFrameTokens;
  auto pit = tokenMap.find(tok);
  if (pit == tokenMap.end() || (!frameId.empty() && pit->second.frameId != frameId)) {
    return;
  }
  const std::string retiredFrameId = pit->second.frameId;
  const std::string retiredOrigin = pit->second.securityOrigin;
  const bool retiredMain = pit->second.isMainFrame;
  auto fit = frameMap.find(retiredFrameId);
  if (fit != frameMap.end() && fit->second == tok) {
    frameMap.erase(fit);
  }
  tokenMap.erase(pit);
  NSString* resetBody = [NSString stringWithFormat:@"{\"type\":\"reset\",\"token\":\"%s\"}", tok.c_str()];
  [self.delegate browser:self
      didReceiveScriptMessage:(isPasswords ? @"dew.passwords" : @"dew.autofill")
                         body:resetBody
                       origin:[NSURL URLWithString:ToNS(retiredOrigin)]
                  isMainFrame:retiredMain];
}

- (void)retireFieldFrame:(const std::string&)frameId isPasswords:(BOOL)isPasswords {
  auto& frameMap = isPasswords ? _passwordFrameTokens : _autofillFrameTokens;
  auto fit = frameMap.find(frameId);
  if (fit != frameMap.end()) {
    const std::string detachedToken = fit->second;
    [self retireFieldToken:detachedToken expectedFrameId:frameId isPasswords:isPasswords];
  }
#ifndef NDEBUG
  auto& tokenMap = isPasswords ? _passwordTokenFrames : _autofillTokenFrames;
  for (const auto& kv : tokenMap) {
    assert(kv.second.frameId != frameId);
  }
#endif
}

- (void)retireFieldFrame:(const std::string&)frameId matchingNonce:(const std::string&)nonce isPasswords:(BOOL)isPasswords {
  if (!DewIsValidHexNonce(nonce)) {
    return;
  }
  auto& frameMap = isPasswords ? _passwordFrameTokens : _autofillFrameTokens;
  auto& tokenMap = isPasswords ? _passwordTokenFrames : _autofillTokenFrames;
  auto fit = frameMap.find(frameId);
  if (fit == frameMap.end()) {
    return;
  }
  const std::string tok = fit->second;
  auto pit = tokenMap.find(tok);
  if (pit != tokenMap.end() && pit->second.frameId == frameId && pit->second.docStreamNonce == nonce) {
    [self retireFieldToken:tok expectedFrameId:frameId isPasswords:isPasswords];
  }
}

- (void)probePasswordStreamWithCompletion:(void (^)(NSString* _Nullable streamToken))completion {
  if (!completion) {
    return;
  }
  CefRefPtr<CefFrame> main = (!_closed && !_discarded && _cefBrowser) ? _cefBrowser->GetMainFrame() : nullptr;
  if (!main || !main->IsValid()) {
    completion(nil);
    return;
  }
  const int query = ++_nextPasswordQuery;
  _passwordQueries[query] = PasswordQuery{main->GetIdentifier().ToString(), [completion copy]};
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_PASSWORD_STREAM);
  msg->GetArgumentList()->SetInt(0, query);
  main->SendProcessMessage(PID_RENDERER, msg);
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf timeoutPasswordQuery:query];
  });
}

- (void)dispatchPasswordPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin
                         completion:(void (^)(NSString* _Nullable resultJSON))completion {
  if (!completion) {
    return;
  }
  NSString* const kNotDispatchedJSON = @"{\"user\":false,\"pass\":false,\"submitted\":false,\"notDispatched\":true}";
  CefRefPtr<CefFrame> main = (!_closed && !_discarded && _cefBrowser) ? _cefBrowser->GetMainFrame() : nullptr;
  if (!main || !main->IsValid() || !payloadJSON.length || !frameOrigin.length) {
    completion(kNotDispatchedJSON);
    return;
  }
  std::string payloadStr, frameOriginStr, pageOriginStr;
  if (!DewExtractStrictUTF8(payloadJSON, &payloadStr) || !DewExtractStrictUTF8(frameOrigin, &frameOriginStr)) {
    completion(kNotDispatchedJSON);
    return;
  }
  if (pageOrigin.length > 0) {
    if (!DewExtractStrictUTF8(pageOrigin, &pageOriginStr)) {
      completion(kNotDispatchedJSON);
      return;
    }
    NSString* currentPageOrigin = DewOriginStringForFrame(main);
    if (!currentPageOrigin || ![currentPageOrigin isEqualToString:pageOrigin]) {
      completion(kNotDispatchedJSON);
      return;
    }
  }
  CefRefPtr<CefFrame> target = nullptr;
  std::string tokStr;
  std::string docNonce;
  if (token.length > 0) {
    if (!DewExtractStrictUTF8(token, &tokStr) || !DewIsValidPasswordToken(tokStr)) {
      completion(kNotDispatchedJSON);
      return;
    }
    auto pit = _passwordTokenFrames.find(tokStr);
    if (pit == _passwordTokenFrames.end() || pit->second.securityOrigin != frameOriginStr) {
      completion(kNotDispatchedJSON);
      return;
    }
    const std::string targetFrameId = pit->second.frameId;
    docNonce = pit->second.docStreamNonce;
    target = _cefBrowser->GetFrameByIdentifier(targetFrameId);
    if (!target || !target->IsValid()) {
      [self retireFieldToken:tokStr expectedFrameId:targetFrameId isPasswords:YES];
      completion(kNotDispatchedJSON);
      return;
    }
  } else {
    target = main;
  }
  NSString* targetOrigin = DewOriginStringForFrame(target);
  if (!targetOrigin || ![targetOrigin isEqualToString:frameOrigin]) {
    completion(kNotDispatchedJSON);
    return;
  }
  const uint64_t deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2000000000ULL;
  const int query = ++_nextPasswordQuery;
  _passwordQueries[query] = PasswordQuery{target->GetIdentifier().ToString(), [completion copy]};
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_PASSWORD_DISPATCH);
  CefRefPtr<CefListValue> args = msg->GetArgumentList();
  args->SetInt(0, query);
  args->SetString(1, payloadStr);
  args->SetString(2, tokStr);
  args->SetString(3, frameOriginStr);
  args->SetString(4, pageOriginStr);
  args->SetString(5, docNonce);
  args->SetString(6, std::to_string(deadlineNs));
  target->SendProcessMessage(PID_RENDERER, msg);
  __weak DewBrowser* weakSelf = self;
  // Wait 500ms past the renderer's monotonic deadline so an aborted fill always reports back before timeout.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf timeoutPasswordQuery:query];
  });
}

- (void)dispatchAutofillPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin {
  [self dispatchAutofillPayloadJSON:payloadJSON
                              token:token
                        frameOrigin:frameOrigin
                         pageOrigin:pageOrigin
                 optionalCompletion:nil];
}

- (void)dispatchAutofillPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin
                         completion:(void (^)(BOOL accepted, BOOL wrote, BOOL unanswered))completion {
  [self dispatchAutofillPayloadJSON:payloadJSON
                              token:token
                        frameOrigin:frameOrigin
                         pageOrigin:pageOrigin
                 optionalCompletion:completion];
}

- (void)dispatchAutofillPayloadJSON:(NSString*)payloadJSON
                              token:(NSString*)token
                        frameOrigin:(NSString*)frameOrigin
                         pageOrigin:(NSString*)pageOrigin
                 optionalCompletion:(void (^ _Nullable)(BOOL accepted, BOOL wrote, BOOL unanswered))completion {
  CefRefPtr<CefFrame> main = (!_closed && !_discarded && _cefBrowser) ? _cefBrowser->GetMainFrame() : nullptr;
  if (!main || !main->IsValid() || !payloadJSON.length || !token.length || !frameOrigin.length) {
    if (completion) {
      completion(NO, NO, NO);
    }
    return;
  }
  std::string payloadStr, tokStr, frameOriginStr, pageOriginStr;
  if (!DewExtractStrictUTF8(payloadJSON, &payloadStr) || !DewExtractStrictUTF8(token, &tokStr) ||
      !DewExtractStrictUTF8(frameOrigin, &frameOriginStr) || !DewIsValidPasswordToken(tokStr)) {
    if (completion) {
      completion(NO, NO, NO);
    }
    return;
  }
  if (pageOrigin.length > 0) {
    if (!DewExtractStrictUTF8(pageOrigin, &pageOriginStr)) {
      if (completion) {
        completion(NO, NO, NO);
      }
      return;
    }
    NSString* currentPageOrigin = DewOriginStringForFrame(main);
    if (!currentPageOrigin || ![currentPageOrigin isEqualToString:pageOrigin]) {
      if (completion) {
        completion(NO, NO, NO);
      }
      return;
    }
  }
  auto pit = _autofillTokenFrames.find(tokStr);
  if (pit == _autofillTokenFrames.end() || pit->second.securityOrigin != frameOriginStr) {
    if (completion) {
      completion(NO, NO, NO);
    }
    return;
  }
  const std::string targetFrameId = pit->second.frameId;
  const std::string docNonce = pit->second.docStreamNonce;
  CefRefPtr<CefFrame> target = _cefBrowser->GetFrameByIdentifier(targetFrameId);
  if (!target || !target->IsValid()) {
    [self retireFieldToken:tokStr expectedFrameId:targetFrameId isPasswords:NO];
    if (completion) {
      completion(NO, NO, NO);
    }
    return;
  }
  NSString* targetOrigin = DewOriginStringForFrame(target);
  if (!targetOrigin || ![targetOrigin isEqualToString:frameOrigin]) {
    if (completion) {
      completion(NO, NO, NO);
    }
    return;
  }
  const uint64_t deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2000000000ULL;
  int query = 0;
  if (completion) {
    query = ++_nextAutofillQuery;
    _autofillQueries[query] = AutofillQuery{target->GetIdentifier().ToString(), [completion copy]};
  }
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_AUTOFILL_DISPATCH);
  CefRefPtr<CefListValue> args = msg->GetArgumentList();
  args->SetInt(0, query);
  args->SetString(1, payloadStr);
  args->SetString(2, tokStr);
  args->SetString(3, frameOriginStr);
  args->SetString(4, pageOriginStr);
  args->SetString(5, docNonce);
  args->SetString(6, std::to_string(deadlineNs));
  target->SendProcessMessage(PID_RENDERER, msg);
  if (query > 0) {
    __weak DewBrowser* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [weakSelf timeoutAutofillQuery:query];
    });
  }
}

- (void)finishAutofillQuery:(int)query fromFrame:(const std::string&)frameId accepted:(BOOL)accepted wrote:(BOOL)wrote unanswered:(BOOL)unanswered {
  auto it = _autofillQueries.find(query);
  if (it == _autofillQueries.end() || it->second.frameId != frameId) {
    return;
  }
  void (^completion)(BOOL, BOOL, BOOL) = it->second.completion;
  _autofillQueries.erase(it);
  if (completion) {
    completion(accepted, wrote, unanswered);
  }
}

- (void)timeoutAutofillQuery:(int)query {
  auto it = _autofillQueries.find(query);
  if (it == _autofillQueries.end()) {
    return;
  }
  void (^completion)(BOOL, BOOL, BOOL) = it->second.completion;
  _autofillQueries.erase(it);
  if (completion) {
    completion(NO, NO, YES);
  }
}

- (void)failAutofillQueries {
  if (_autofillQueries.empty()) {
    return;
  }
  auto pending = std::move(_autofillQueries);
  _autofillQueries.clear();
  for (auto& kv : pending) {
    if (kv.second.completion) {
      kv.second.completion(NO, NO, YES);
    }
  }
}

- (void)finishPasswordQuery:(int)query fromFrame:(const std::string&)frameId result:(NSString* _Nullable)result {
  auto it = _passwordQueries.find(query);
  if (it == _passwordQueries.end() || it->second.frameId != frameId) {
    return;
  }
  void (^completion)(NSString* _Nullable) = it->second.completion;
  _passwordQueries.erase(it);
  if (completion) {
    completion(result);
  }
}

- (void)timeoutPasswordQuery:(int)query {
  auto it = _passwordQueries.find(query);
  if (it == _passwordQueries.end()) {
    return;
  }
  void (^completion)(NSString* _Nullable) = it->second.completion;
  _passwordQueries.erase(it);
  if (completion) {
    completion(nil);
  }
}

- (void)failPasswordQueries {
  if (_passwordQueries.empty()) {
    return;
  }
  auto pending = std::move(_passwordQueries);
  _passwordQueries.clear();
  for (auto& kv : pending) {
    if (kv.second.completion) {
      kv.second.completion(nil);
    }
  }
}

- (void)navigationHistoryWithCompletion:(void (^)(NSArray<DewNavigationEntry*>*))completion {
  if (!_cefBrowser) {
    completion(@[]);
    return;
  }
  class Visitor : public CefNavigationEntryVisitor {
   public:
    explicit Visitor(void (^done)(NSArray<DewNavigationEntry*>*)) : done_(done), list_([NSMutableArray array]) {}
    ~Visitor() override {
      NSMutableArray* list = list_;
      NSInteger cur = current_;
      for (NSUInteger i = 0; i < list.count; ++i) {
        ((DewNavigationEntry*)list[i]).offset = (NSInteger)i - cur;
      }
      void (^done)(NSArray<DewNavigationEntry*>*) = done_;
      dispatch_async(dispatch_get_main_queue(), ^{
        done(list);
      });
    }
    bool Visit(CefRefPtr<CefNavigationEntry> entry, bool current, int index, int total) override {
      DewNavigationEntry* e = [DewNavigationEntry new];
      e.url = DewBlockedPageShownURL(ToURL(entry->GetURL()));
      e.title = DewBlockedPageShownTitle(ToNS(entry->GetTitle()));
      [list_ addObject:e];
      if (current) {
        current_ = index;
      }
      return true;
    }

   private:
    void (^done_)(NSArray<DewNavigationEntry*>*);
    NSMutableArray* list_;
    NSInteger current_ = 0;
    IMPLEMENT_REFCOUNTING(Visitor);
  };
  _cefBrowser->GetHost()->GetNavigationEntries(new Visitor(completion), false);
}

- (void)reloadIgnoringCache:(BOOL)ignoringCache {
  DewPumpNoteFastLoadBurst();  // a navigation starts: fast burst + busy bound (DewPumpBound.h)
  // A certificate warning stays through its reload (Dew's warning, at its address), until a document commits or the next
  // failure replaces it, as `retryFailedLoad` keeps an error card: cleared, Chromium's error page would show meanwhile
  // with the old page's address.
  if (!(_errorCode <= -200 && _errorCode >= -299)) {
    [self clearError];
  }
  [self endDiscard];
  if (_isCrashed) {
    _isCrashed = NO;
    [self notify:DewStateFieldCrash];
  }
  if (!_cefBrowser) {
    return;
  }
  if (ignoringCache) {
    _cefBrowser->ReloadIgnoreCache();
  } else {
    _cefBrowser->Reload();
  }
}

- (void)retryFailedLoad {
  // No `clearError`: the error card stays until a document commits (`onLoadStartMainFrame`) or the next failure
  // replaces the error (`onLoadError`). Chrome's own retry reloads the main frame the same way.
  if (_errorCode == 0 || _isCrashed || _discarded || !_cefBrowser) {
    return;
  }
  _cefBrowser->Reload();
}

- (void)stopLoading {
  if (_cefBrowser) {
    _cefBrowser->StopLoad();
    [self syncCommittedURL];
  }
}

// OnAddressChange reports the pending URL of browser-initiated navigations; when a load ends without
// committing (stopLoading, canceled by policy, aborted), state.url must return to the committed URL.
- (void)syncCommittedURL {
  if (!_cefBrowser) {
    return;
  }
  CefRefPtr<CefFrame> main = _cefBrowser->GetMainFrame();
  NSURL* committed = main ? ToURL(main->GetURL()) : nil;
  if (!committed || [committed.absoluteString hasPrefix:@"chrome-error://"] || [committed isEqual:_url]) {
    return;
  }
  if (_errorCode != 0 && [_failedURL isEqual:_url]) {
    return;  // keep showing the failed URL next to the error
  }
  _url = committed;
  NSString* scheme = committed.scheme.lowercaseString;
  _isSecure = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"wss"];
  [self notify:DewStateFieldURL];
}

// MARK: Find / zoom / audio

- (void)find:(NSString*)text forward:(BOOL)forward matchCase:(BOOL)matchCase findNext:(BOOL)findNext {
  if (!_cefBrowser) {
    return;
  }
  if (!text.length) {
    [self stopFindingClearSelection:YES];
    [self.delegate browser:self findResultCount:0 activeOrdinal:0 final:YES];
    return;
  }
  // CEF's `findNext` is Chrome's `find_match` (`FindTabHelper::StartFinding`), not "step": false only highlights the
  // matches and activates none, so the page had no current match, its first ordinal was 0, and the first step's request
  // went to whatever frame the page had focused (Chrome's first search moves that focus to the active match's frame).
  // Chrome's find bar always passes true: a text other than the session's starts a new session on its first match, the
  // session's text steps. A new search (`findNext` false) for the session's own text is not a step: it changes
  // nothing, as before, when Chromium didn't answer it (the bar's search as it opens can come twice).
  if (!findNext && _findSession && [text isEqualToString:_findSession] && matchCase == _findSessionMatchCase) {
    return;
  }
  _findSession = [text copy];
  _findSessionMatchCase = matchCase;
  _cefBrowser->GetHost()->Find(ToStd(text), forward, matchCase, true);
}

- (void)stopFindingClearSelection:(BOOL)clearSelection {
  _findSession = nil;
  if (_cefBrowser) {
    _cefBrowser->GetHost()->StopFinding(clearSelection);
  }
}

// The engine's own count and active match ordinal (Chrome's find bar shows the same). Before the session's first
// final result the ordinal can be 0 (no match active yet); the find bar shows that as the first.
- (void)onFindResult:(int)count ordinal:(int)ordinal final:(BOOL)isFinal {
  [self.delegate browser:self findResultCount:MAX(count, 0) activeOrdinal:MAX(ordinal, 0) final:isFinal];
}

- (void)setZoomLevel:(double)level {
  __weak DewBrowser* weakSelf = self;
  [self whenCreated:^{
    DewBrowser* s = weakSelf;
    if (!s || !s->_cefBrowser) {
      return;
    }
    s->_cefBrowser->GetHost()->SetZoomLevel(level);
    s->_zoomLevel = level;
    [s notify:DewStateFieldZoom];
    [s topEdgeLayoutChanged];
  }];
}

using PageWidthFitZoom = bool (*)(int, double, void (*)(int, bool));

static PageWidthFitZoom PageWidthFitExport() {
  static auto setter = reinterpret_cast<PageWidthFitZoom>(
      dew::EngineExport(dew::FrameworkImage(), "page_fit_zoom_v1"));
  return setter;
}

static void PageWidthFitEnded(int browserID, bool manualZoom) {
  DewBrowser* browser = [[DewEngineCore current] browserForCefIdentifier:browserID];
  if ([browser.delegate respondsToSelector:@selector(browser:didEndPageWidthFitForManualZoom:)]) {
    [browser.delegate browser:browser didEndPageWidthFitForManualZoom:manualZoom];
  }
}

- (BOOL)supportsPageWidthFit { return !_internal && PageWidthFitExport() != nullptr; }
- (BOOL)pageWidthFitVisible { return _pageWidthFitVisible; }
- (NSSize)pageWidthFitViewport {
  return NSMakeSize(NSWidth(_lastGhostFrame) - _insets.left - _insets.right,
                    NSHeight(_lastGhostFrame) - _insets.top - _insets.bottom);
}

- (BOOL)pageWidthFitGeometryInMotion {
  NSWindow* window = _hostView.window;
  return _dividerResizeActive || _hostView.inLiveResize || (window && [GhostMovesHeldWindows() containsObject:window]);
}

- (void)clearPageWidthFitReply {
  if (_pageWidthFitTimeout) {
    dispatch_source_cancel(_pageWidthFitTimeout);
    _pageWidthFitTimeout = nil;
  }
  _pageWidthFitReply = nil;
  _pageWidthFitTimedOut = NO;
}

- (void)stopPageWidthFitObservation {
  [self clearPageWidthFitReply];
  if (!_pageWidthFitFrame) {
    return;
  }
  if (_pageWidthFitFrame->IsValid()) {
    auto message = CefProcessMessage::Create(DEW_MSG_PAGE_WIDTH_FIT);
    message->GetArgumentList()->SetInt(0, _pageWidthFitTicket);
    message->GetArgumentList()->SetInt(1, 0);
    _pageWidthFitFrame->SendProcessMessage(PID_RENDERER, message);
  }
  _pageWidthFitFrame = nullptr;
}

- (BOOL)pageWidthFitFrameIsCurrent:(CefRefPtr<CefFrame>)main {
  return !_navigationPendingSince && _pageWidthFitContentGeneration == _contentGeneration &&
         main && main->IsValid() && _pageWidthFitFrame && _pageWidthFitFrame->IsValid() &&
         main->GetIdentifier().ToString() == _pageWidthFitFrame->GetIdentifier().ToString();
}

- (void)samplePageWidthFitWithSize:(NSSize)size
                    expectedScale:(double)scale
                       actualWidth:(int)actualWidth
              previousFittedWidth:(int)previousWidth
                            fitted:(BOOL)fitted
                        completion:(void (^)(DewPageWidthFitReading, int, int, int, double, BOOL))completion {
  CefRefPtr<CefFrame> main = (!_closed && !_discarded && !_navigationPendingSince && _pageWidthFitVisible && _cefBrowser)
      ? _cefBrowser->GetMainFrame() : nullptr;
  if (!main || !main->IsValid()) {
    if (completion && !_navigationPendingSince) completion(DewPageWidthFitReadingUnavailable, 0, 0, 0, 0, NO);
    return;
  }
  if (![self pageWidthFitFrameIsCurrent:main]) {
    [self stopPageWidthFitObservation];
    _pageWidthFitFrame = main;
    _pageWidthFitContentGeneration = _contentGeneration;
    ++_pageWidthFitTicket;
  }
  [self clearPageWidthFitReply];
  const int query = ++_pageWidthFitQuery;
  _pageWidthFitReply = [completion copy];
  auto message = CefProcessMessage::Create(DEW_MSG_PAGE_WIDTH_FIT);
  auto args = message->GetArgumentList();
  args->SetInt(0, _pageWidthFitTicket);
  args->SetInt(1, query);
  args->SetDouble(2, scale);
  args->SetDouble(3, size.width);
  args->SetDouble(4, size.height);
  args->SetInt(5, actualWidth);
  args->SetBool(6, fitted);
  args->SetInt(7, previousWidth);
  main->SendProcessMessage(PID_RENDERER, message);

  if (!completion) return;  // Baseline refreshes stay silent, including when the renderer replies late.
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  _pageWidthFitTimeout = timer;
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_MSEC * 50);
  __weak DewBrowser* weakSelf = self;
  dispatch_source_set_event_handler(timer, ^{
    DewBrowser* s = weakSelf;
    if (s && s->_pageWidthFitQuery == query && s->_pageWidthFitReply) {
      auto reply = s->_pageWidthFitReply;
      CefRefPtr<CefFrame> current = s->_cefBrowser ? s->_cefBrowser->GetMainFrame() : nullptr;
      if (![s pageWidthFitFrameIsCurrent:current]) {
        [s clearPageWidthFitReply];
      } else if (s->_pageWidthFitTimedOut) {
        [s clearPageWidthFitReply];
        reply(DewPageWidthFitReadingUnavailable, 0, 0, 0, 0, NO);
      } else {
        s->_pageWidthFitTimedOut = YES;
        reply(DewPageWidthFitReadingTimedOut, 0, 0, 0, 0, NO);
      }
    }
  });
  dispatch_resume(timer);
}

- (BOOL)setPageWidthFitFactor:(double)factor {
  auto setter = PageWidthFitExport();
  if (!setter || !_cefBrowser || _closed) {
    return NO;
  }
  if (!setter(_cefBrowser->GetIdentifier(), log(factor) / log(1.2), PageWidthFitEnded)) {
    return NO;
  }
  [self topEdgeLayoutChanged];
  return YES;
}

- (void)refreshZoomLevel {
  if (!_cefBrowser) {
    return;
  }
  double z = _cefBrowser->GetHost()->GetZoomLevel();
  if (fabs(z - _zoomLevel) > 0.0001) {
    _zoomLevel = z;
    [self notify:DewStateFieldZoom];
    [self topEdgeLayoutChanged];
  }
}

- (void)setAudioMuted:(BOOL)muted {
  __weak DewBrowser* weakSelf = self;
  [self whenCreated:^{
    DewBrowser* s = weakSelf;
    if (!s || !s->_cefBrowser) {
      return;
    }
    s->_cefBrowser->GetHost()->SetAudioMuted(muted);
    s->_isMuted = muted;
    [s notify:DewStateFieldAudio];
  }];
}

// MARK: State callbacks

- (void)notify:(DewStateFields)fields {
  if (_closed) {
    return;
  }
  _pendingFields |= fields;
  if (_flushScheduled) {
    return;
  }
  _flushScheduled = YES;
  __weak DewBrowser* weakSelf = self;
  // Coalesce bursts of Chromium callbacks into one delegate call per run-loop turn.
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
    DewBrowser* s = weakSelf;
    if (!s) {
      return;
    }
    s->_flushScheduled = NO;
    DewStateFields f = s->_pendingFields;
    s->_pendingFields = 0;
    if (f && !s->_closed) {
      [s.delegate browser:s didChangeState:f];
    }
  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
}

- (void)clearError {
  if (_errorCode != 0) {
    _errorCode = 0;
    _failedLoadWasPost = NO;
    _errorDescription = nil;
    _failedURL = nil;
    [self notify:DewStateFieldLoading];
  }
}

- (void)onAddressChange:(NSURL*)url {
  if ([url.absoluteString hasPrefix:@"chrome-error://"]) {
    return;
  }
  // A login pop-up back on its opener's site after its grant: it finished like a sign-in (patch 0054).
  for (NSString* topLevelSite in _loginPopupFreshGrants.allValues) {
    if (DewURLIsOnSite(url, topLevelSite)) {
      _loginPopupReturned = YES;
    }
  }
  if (_keepsLoadedURL) {
    if ([url.absoluteString isEqualToString:@"about:blank"]) {
      return;  // the blank it was made at, before the queued load: the address stays the load's
    }
    _keepsLoadedURL = NO;
  }
  NSURL* prevURL = _url;
  BOOL hostChanged = ![url.host isEqualToString:prevURL.host];
  _url = url;
  NSString* scheme = url.scheme.lowercaseString;
  _isSecure = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"wss"];
  DewStateFields f = DewStateFieldURL;
  if (_errorCode != 0 && _failedURL && ![_failedURL isEqual:url]) {
    [self clearError];
  }
  if (hostChanged && (_faviconURL || _pendingFaviconURL)) {
    _faviconURL = nil;
    _faviconURLFetched = nil;
    _pendingFaviconURL = nil;
    ++_faviconFetchGen;
    f |= DewStateFieldFavicon;
    [self.delegate browser:self didUpdateFavicon:nil];
  }
  // Refresh history whenever this isn't a fresh doc-1 initial address (e.g. doc > 1, existing history, or SPA
  // `history.pushState` / `#fragment` change on doc 1 where `prevURL` already held a prior address).
  if (_documentGeneration > 1 || _canGoBack || _canGoForward || (prevURL != nil && ![prevURL isEqual:url])) {
    f |= [self refreshHistoryState];
  }
  [self notify:f];
}

- (void)onTitleChange:(NSString*)title {
  if ([title isEqualToString:_title]) {
    _titleURL = _url;
    return;
  }
  _title = [title copy];
  _titleURL = _url;
  [self notify:DewStateFieldTitle];
}

- (void)onFaviconURLs:(NSArray<NSURL*>*)urls {
  NSURL* best = nil;
  for (NSURL* u in urls) {
    NSString* ext = u.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"svg"]) {
      continue;
    }
    best = u;
    break;
  }
  if (!best) {
    best = urls.firstObject;
  }
  if (!best || !_cefBrowser || _closed) {
    return;
  }
  if ([best isEqual:_faviconURLFetched]) {
    if (_pendingFaviconURL) {
      _pendingFaviconURL = nil;
      ++_faviconFetchGen;
    }
    return;
  }
  if ([best isEqual:_pendingFaviconURL]) {
    return;
  }
  // Defer both publishing `_faviconURL` (which would trigger an uncached cookie-less URLSession / S2 download in
  // FaviconLoader mid-load) and CEF's `DownloadImage` + decode until active page loading completes (1.5 s fallback for
  // stalled loads), keeping favicon network/decode completely off the FCP/loadEventEnd critical path.
  if (_isLoading) {
    _pendingFaviconURL = best;
    const NSUInteger gen = ++_faviconFetchGen;
    __weak DewBrowser* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      DewBrowser* s = weakSelf;
      if (s && !s->_closed && s->_faviconFetchGen == gen && s->_pendingFaviconURL) {
        NSURL* pending = s->_pendingFaviconURL;
        s->_pendingFaviconURL = nil;
        [s fetchFavicon:pending];
      }
    });
    return;
  }
  _pendingFaviconURL = nil;
  ++_faviconFetchGen;
  [self fetchFavicon:best];
}

- (void)fetchFavicon:(NSURL*)url {
  if (!url || !_cefBrowser) {
    return;
  }
  if ([url isEqual:_faviconURLFetched]) {
    return;
  }
  _faviconURLFetched = url;
  _faviconURL = url;
  // Defer notifying DewStateFieldFavicon until DownloadImage finishes so FaviconLoader never fires a duplicate
  // URLSession fetch racing Chromium's own cookie-authenticated favicon download.
  class Callback : public CefDownloadImageCallback {
   public:
    explicit Callback(DewBrowser* b) : browser_(b) {}
    void OnDownloadImageFinished(const CefString& image_url, int http_status_code, CefRefPtr<CefImage> image) override {
      DewBrowser* b = browser_;
      if (!b || b.isClosed) {
        return;
      }
      const BOOL matchesCurrent = [ToURL(image_url) isEqual:b.faviconURL];
      if (!image || image->IsEmpty()) {
        if (matchesCurrent) {
          [b notify:DewStateFieldFavicon];
        }
        return;
      }
      NSImage* ns = nil;
      int pw = 0, ph = 0;
      CefRefPtr<CefBinaryValue> bmp =
          image->GetAsBitmap(2.0f, CEF_COLOR_TYPE_RGBA_8888, CEF_ALPHA_TYPE_PREMULTIPLIED, pw, ph);
      if (!bmp || pw <= 0 || ph <= 0) {
        bmp = image->GetAsBitmap(1.0f, CEF_COLOR_TYPE_RGBA_8888, CEF_ALPHA_TYPE_PREMULTIPLIED, pw, ph);
      }
      const size_t expectedBytes = (pw > 0 && ph > 0) ? (size_t)pw * (size_t)ph * 4 : 0;
      if (bmp && expectedBytes > 0 && bmp->GetSize() >= expectedBytes) {
        NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                                        pixelsWide:pw
                                                                        pixelsHigh:ph
                                                                     bitsPerSample:8
                                                                   samplesPerPixel:4
                                                                          hasAlpha:YES
                                                                          isPlanar:NO
                                                                    colorSpaceName:NSCalibratedRGBColorSpace
                                                                      bitmapFormat:0
                                                                       bytesPerRow:pw * 4
                                                                      bitsPerPixel:32];
        if (rep && rep.bitmapData) {
          bmp->GetData(rep.bitmapData, expectedBytes, 0);
          ns = [[NSImage alloc] initWithSize:NSMakeSize(image->GetWidth(), image->GetHeight())];
          [ns addRepresentation:rep];
        }
      }
      if (!ns) {
        CefRefPtr<CefBinaryValue> png = image->GetAsPNG(2.0f, true, pw, ph);
        if (!png) {
          png = image->GetAsPNG(1.0f, true, pw, ph);
        }
        if (png) {
          NSMutableData* data = [NSMutableData dataWithLength:png->GetSize()];
          png->GetData(data.mutableBytes, data.length, 0);
          ns = [[NSImage alloc] initWithData:data];
          if (ns) {
            ns.size = NSMakeSize(image->GetWidth(), image->GetHeight());
          }
        }
      }
      if (matchesCurrent) {
        [b notify:DewStateFieldFavicon];
        if (ns) {
          [b.delegate browser:b didUpdateFavicon:ns];
        }
      }
    }

   private:
    __weak DewBrowser* browser_;
    IMPLEMENT_REFCOUNTING(Callback);
  };
  _cefBrowser->GetHost()->DownloadImage(ToStd(url.absoluteString), true, 64, false, new Callback(self));
}

- (void)onFullscreen:(BOOL)fullscreen {
  if (_isFullscreen == fullscreen) {
    return;
  }
  _isFullscreen = fullscreen;
  [self notify:DewStateFieldFullscreen];
}

- (void)onLoadingProgress:(double)progress {
  if (_progress == progress) {
    return;
  }
  const double previous = _progress;
  _progress = progress;
  // Hidden tabs don't need intermediate ~100 ms sidebar progress-pill updates; keep the first 0 -> >0 transition so
  // `TabRuntime.externalLinkDidRedirect` fires promptly, while onLoadingState: handles start/end and setVisible:YES
  // flushes the live progress immediately when shown.
  if (!_active && previous > 0.0 && progress > 0.0 && progress < 1.0) {
    return;
  }
  [self notify:DewStateFieldLoading];
}

// Back / forward from the navigation controller's live position: the current entry (the pending one during a history
// navigation, as Chrome's own toolbar shows it) against the entry count. CEF's canGoBack / canGoForward
// (OnLoadingStateChange, CefBrowserHost::CanGoBack) are recomputed only when loading starts or stops, so a page that
// committed while a load was going on — real pages usually still are when the next one commits, and a slow page keeps
// loading after it — left them stale until the load finished (found: no back after the first navigation; back
// or forward, never both). Called at every loading change, address change and commit. Returns
// DewStateFieldNavigation if they changed.
- (DewStateFields)refreshHistoryState {
  if (!_cefBrowser || _closed) {
    return 0;
  }
  class Visitor : public CefNavigationEntryVisitor {
   public:
    bool Visit(CefRefPtr<CefNavigationEntry>, bool current, int index, int total) override {
      if (!current) {
        return true;
      }
      index_ = index;
      total_ = total;
      return false;
    }
    int index_ = -1, total_ = 0;

   private:
    IMPLEMENT_REFCOUNTING(Visitor);
  };
  // Synchronous: DewBrowser runs on the main thread, CEF's UI thread. No entries yet: nothing to change.
  CefRefPtr<Visitor> visitor = new Visitor();
  _cefBrowser->GetHost()->GetNavigationEntries(visitor, false);
  if (visitor->index_ < 0) {
    return 0;
  }
  const BOOL back = visitor->index_ > 0, forward = visitor->index_ < visitor->total_ - 1;
  if (_canGoBack == back && _canGoForward == forward) {
    return 0;
  }
  _canGoBack = back;
  _canGoForward = forward;
  return DewStateFieldNavigation;
}

- (void)onLoadingState:(BOOL)loading canGoBack:(BOOL)back canGoForward:(BOOL)forward {
  DewStateFields f = 0;
  if (loading && _discarded) {
    // The page's old error goes first, while it still reads as freed (a report of it never looks like a load that
    // ended), then it's loading.
    [self clearError];  // an error the page had before it was freed isn't this load's
    _discarded = NO;
    _evictedForMemory = NO;
    f |= DewStateFieldDiscard;
  }
  if (_isLoading != loading) {
    _isLoading = loading;
    [self updateLoadingPumpCount];
    if (!loading) {
      if (_topEdgeProvisional) {
        [self requestTopSample:0.25];  // a held provisional sample is replaced by one taken now the page has loaded
      } else if (_topSampleWanted) {
        [self pumpTopSample];  // a capture held while the page finished loading
      } else {
        [self pumpThumbnailIfNeeded];
      }
    }
    f |= DewStateFieldLoading;
    if (!loading) {
      _progress = 1.0;
      // A navigation that ended without committing or failing (stopped, a download, a 204) is over too.
      f |= [self endPendingNavigation];
      [self refreshZoomLevel];
      [self syncCommittedURL];
      if (!_mainRendererPID) {
        [self askMainRendererPIDIfUnknown];
      }
      if (_pendingFaviconURL) {
        NSURL* pending = _pendingFaviconURL;
        _pendingFaviconURL = nil;
        ++_faviconFetchGen;
        [self fetchFavicon:pending];
      } else if (!_faviconURLFetched && _url && ([_url.scheme isEqualToString:@"http"] || [_url.scheme isEqualToString:@"https"])) {
        NSURL* ico = [NSURL URLWithString:@"/favicon.ico" relativeToURL:_url].absoluteURL;
        [self fetchFavicon:ico];
      }
    }
  }
  if (_canGoBack != back || _canGoForward != forward) {
    _canGoBack = back;
    _canGoForward = forward;
    f |= DewStateFieldNavigation;
  }
  // When `!loading` with no pending navigation, CEF's `OnLoadingStateChange` already carries exact committed
  // `back`/`forward` values from NavigationController, so skip the synchronous `GetNavigationEntries` walk.
  if ((loading || _navigationPendingSince != nil) && (_documentGeneration > 1 || _canGoBack || _canGoForward)) {
    f |= [self refreshHistoryState];
  }
  if (loading && _isCrashed) {
    _isCrashed = NO;
    f |= DewStateFieldCrash;
  }
  if (f) {
    [self notify:f];
  }
}

- (void)onLoadStartMainFrame:(NSURL*)documentURL {
  if (_active) {
    DewPumpNoteFastLoadBurst();  // visible document commit: avoid 33 ms pump watchdog stall before FCP
  }
  [self endDiscard];
  _awaitingDocument = NO;
  // A document committed: an error shown for this page is over. Chromium's own retry of an error page (auto-reload) and
  // any later load of the failed address commit without Dew asking, and `onAddressChange` clears only for another
  // address. CEF never reports an error page's commit here (`OnLoadError` alone); chrome-error:// is never taken for one.
  if (![documentURL.scheme.lowercaseString isEqualToString:@"chrome-error"]) {
    [self clearError];
  }
  [self mainDocumentCommitted:documentURL];
  ++_documentGeneration;  // a screenshot of the previous document must never recolour this one
  _documentCommittedAt = DewUptime();
  _loadEndAt = 0;
  if (_loadEndRecaptureTimer) {
    dispatch_source_cancel(_loadEndRecaptureTimer);
    _loadEndRecaptureTimer = nil;
  }
  if (_canvasColorTimer) {
    dispatch_source_cancel(_canvasColorTimer);
    _canvasColorTimer = nil;
  }
  if (_topDirtyTimer) {
    dispatch_source_cancel(_topDirtyTimer);
    _topDirtyTimer = nil;
  }
  ++_topSamplePump;  // a pending deadline belongs to the previous document
  ++_topSampleRefresh;
  _topSampleRefreshArmed = NO;
  _topSampleRefreshHeldForVideo = NO;
  _topSampleWanted = NO;
  _topSampleNotBefore = 0;
  _topSampleFailures = 0;
  _topSampleSurfaceRetries = 0;
  _topDirty = NO;
  _lastDirtyAt = 0;
  ++_churnEndCheck;
  _pageScrollSettled = YES;
  _topSignature = nil;
  _acceptedSignature = nil;
  _topChurnInterval = 1.0;
  _topDynamicRefreshUnchanged = 0;
  _documentURL = documentURL;
  _titleURL = nil;
  _topEdgePageURL = nil;
  _lastPictureURL = nil;
  _lastPictureAt = 0;
  _thumbnailNeeded = NO;
  _topSampleGeometryRetries = 0;
  // Unknown until the new document reports it (it may open scrolled: a restored position, an anchor).
  _pageScrolledFromTop = NO;
  _scrollStateKnown = NO;
  ++_activityGeneration;
  // The new document's first report binds it (DEW_MSG_COLORS).
  _colorDocument = nil;
  if (_dividerResizeInFlight) {
    [self completeDividerResizeFrameWaitRendered:NO];
  }
  // The previous document's colors go before anyone hears of the new one (the top bar's band holds on what it shows).
  _scrollbarGutter = 0;
  if (_themeColor || _pageTopColor || _pageBackgroundColor || _topEdge || _topEdgeSampled || _underBarColor || _underBarTop) {
    _themeColor = nil;
    _pageTopColor = nil;
    _topEdge = nil;
    _topEdgeSampled = NO;
    _pageBackgroundColor = nil;
    _underBarColor = nil;
    _underBarTop = NO;
    _pageBackgroundDefault = NO;
    _topKey = nil;
    _acceptedTopKey = nil;
    _topEdgeProvisional = NO;
    [self notify:DewStateFieldColors];
  }
  [self.delegate browserDidStartMainDocument:self];
  _editableFrames.clear();
  _mediaFocusFrames.clear();
  _pendingAncestorArms.clear();
  [self clearFieldTokenBindings];
  [self failPasswordQueries];
  _contentMIMEType = nil;
  if (_documentGeneration > 1 || _canGoBack || _canGoForward) {
    if (DewStateFields history = [self refreshHistoryState]) {
      [self notify:history];  // the new page committed: its place in the history
    }
  }
  if (_isEditableFocused || _isMediaFocused) {
    _isEditableFocused = NO;
    _isMediaFocused = NO;
    [self notify:DewStateFieldFocus];
  }
}

// MARK: Main content (additive: none of this touches isLoading, progress, the error or the top-color sampling)

/// Ends a pending main-frame navigation; returns DewStateFieldContent if there was one.
- (DewStateFields)endPendingNavigation {
  if (!_navigationPendingSince) {
    return 0;
  }
  _navigationPendingSince = nil;
  _pendingNavigationURL = nil;
  return DewStateFieldContent;
}

/// A new document generation without its main content yet (a commit, a failure, a renderer exit), ending a pending
/// navigation unless `keepPending`; returns DewStateFieldContent if anything changed.
- (DewStateFields)resetMainContentKeepingPending:(BOOL)keepPending {
  ++_contentGeneration;
  DewStateFields f = keepPending ? 0 : [self endPendingNavigation];
  if (_mainContentLoadedAt) {
    _mainContentLoadedAt = nil;
    f |= DewStateFieldContent;
  }
  return f;
}

- (DewStateFields)resetMainContent {
  return [self resetMainContentKeepingPending:NO];
}

/// A main-frame document committed: asks its renderer to say when the document current there now reaches
/// DOMContentLoaded (the helper answers at once if it already has). The commit's generation goes with the question and
/// comes back with the answer, so a late answer about the previous document is dropped (`DEW_MSG_CONTENT`). A new
/// browser's about:blank commits while its first real navigation is already under way: that one stays pending (else
/// the blank page would count as the page's content).
- (void)mainDocumentCommitted:(NSURL*)documentURL {
  [self mainDocumentCommittedForNoDew:documentURL];  // another site's document ends "Run this page without Dew"
  [self callOffPing];  // asked of the previous document: its answer may never come
  if (_mainRendererPID && [self currentMainRendererPID] == 0) {
    _mainRendererPID = 0;  // another main frame (another renderer): its pid isn't known yet
    _mainRendererFrame.clear();
  }
  // DEW_MSG_CONTENT below replies with the main renderer PID at DOMContentLoaded (and onLoadingState(NO) falls back to
  // askMainRendererPIDIfUnknown if still unset), avoiding a redundant DEW_MSG_PING round-trip on every commit.
  const BOOL blankBeforePending = [documentURL.absoluteString hasPrefix:@"about:blank"] && _pendingNavigationURL &&
                                  ![_pendingNavigationURL.absoluteString hasPrefix:@"about:blank"];
  if (DewStateFields f = [self resetMainContentKeepingPending:blankBeforePending]) {
    [self notify:f];
  }
  CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
  if (main) {
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_CONTENT);
    msg->GetArgumentList()->SetInt(0, (int)_contentGeneration);
    main->SendProcessMessage(PID_RENDERER, msg);
  }
}

- (void)mainContentLoaded {
  if (_mainContentLoadedAt || _errorCode != 0) {
    return;
  }
  _mainContentLoadedAt = [NSDate date];
  [self notify:DewStateFieldContent];
}

- (void)onMainFrameNavigationStarted:(NSURL*)url redirect:(BOOL)redirect post:(BOOL)post {
  if (!redirect && _active) {
    DewPumpNoteFastLoadBurst();  // visible link click, CDP Page.navigate, or cross-doc nav: keep pump burst active through FCP
  }
  _chromeMadeFirstPage = NO;
  if (![url.absoluteString isEqualToString:@"about:blank"]) {
    _openedForChromeNewTabPage = NO;  // on its way somewhere (an extension's tabs.update): no longer a blank anchor tab
  }
  _pendingNavigationURL = url;
  _lastNavigationIsPost = post;  // a redirect can turn a POST into a GET (302, 303)
  if (_navigationPendingSince && redirect) {
    return;  // the same navigation, redirected
  }
  _navigationPendingSince = [NSDate date];
  [self notify:DewStateFieldContent];
}

/// A main-frame navigation ended with ERR_ABORTED (it became a download, `OnBeforeBrowse` canceled its redirect, another
/// navigation replaced it): no error and no commit, so it's no longer pending, unless the abort is an older navigation's
/// (a replaced one's abort can come after its replacement started: that one stays pending).
- (void)onMainFrameNavigationAborted:(NSURL*)url {
  if (url && _pendingNavigationURL && [url isEqual:_pendingNavigationURL]) {
    if (DewStateFields f = [self endPendingNavigation]) {
      [self notify:f];
    }
  }
}

/// The current main frame's document finished loading: its DOMContentLoaded is behind it (a document without the
/// helper's script, one back from the back-forward cache). Never an error page's load: its `OnLoadError` came first and
/// the error stays until the next commit (`mainContentLoaded`); its frame can report the failed address.
- (void)onMainFrameLoadEnded:(CefRefPtr<CefFrame>)frame {
  CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
  if (!frame || !main || frame->GetIdentifier().ToString() != main->GetIdentifier().ToString() ||
      [ToURL(main->GetURL()).scheme.lowercaseString isEqualToString:@"chrome-error"]) {
    return;
  }
  [self mainContentLoaded];
}

- (void)armLoadEndRecaptureTimerForGeneration:(NSUInteger)generation loadEndAt:(NSTimeInterval)loadEndAt {
  if (_loadEndRecaptureTimer) {
    dispatch_source_cancel(_loadEndRecaptureTimer);
    _loadEndRecaptureTimer = nil;
  }
  __weak DewBrowser* weakSelf = self;
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                            DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 20);
  __weak dispatch_source_t weakTimer = timer;
  dispatch_source_set_event_handler(timer, ^{
    DewBrowser* s = weakSelf;
    dispatch_source_t t = weakTimer;
    if (s && t && s->_loadEndRecaptureTimer == t) {
      dispatch_source_cancel(t);
      s->_loadEndRecaptureTimer = nil;
    }
    if (s && s->_documentGeneration == generation) {
      // A document the color observer doesn't run in never reports its scroll: take it as at its top, as before.
      s->_scrollStateKnown = YES;
      if (!s->_topEdgeSampled || s->_topEdgeProvisional || s->_acceptedAt < loadEndAt) {
        [s scheduleTopColorSample:0];
      }
    }
  });
  _loadEndRecaptureTimer = timer;
  dispatch_resume(timer);
}

- (void)onLoadEndMainFrame:(int)httpStatus {
  // Without Dew (developer mode) no script reports DOMContentLoaded: the load's end stands in for it, so the reload's
  // cover and the slow-page wait end as for any page.
  if (_noDewSite && [DewSiteOfURL(_url) isEqualToString:_noDewSite]) {
    [self mainContentLoaded];
  }
  [self askMainRendererPIDIfUnknown];
  [self observeContentFrames];  // a cross-process navigation brings a new RWHV
  [self scheduleContentFill];
  // The first frame of the new page may not be on the surface yet at 0.25 s: sample again once it has painted.
  // (A rendered-strip fallback, fromSurface:false, hit a CHECK in CefDevToolsController with DevTools open.)
  [self scheduleTopColorSample:0.25];
  const NSUInteger generation = _documentGeneration;
  const NSTimeInterval loadEndAt = DewUptime();
  _loadEndAt = loadEndAt;
  __weak DewBrowser* weakSelf = self;
  if (_loadEndRecaptureTimer) {
    dispatch_source_cancel(_loadEndRecaptureTimer);
    _loadEndRecaptureTimer = nil;
  }
  // Cancellable 1.2 s post-load recapture safety net (visible tabs only — hidden tabs arm it on show in setVisible:YES):
  // canceled as soon as a non-provisional post-load top sample succeeds and `_scrollStateKnown` is set (zero dead
  // wakeups on settled pages), while still catching late FOUT / unloaded frames or pages without kColorObserver.
  if (_active) {
    [self armLoadEndRecaptureTimerForGeneration:generation loadEndAt:loadEndAt];
  }
  // Its canvas: with no report taken 1.5 s after the load (about:blank, chrome://, extension pages, a renderer
  // without the observer), the previous page's color goes (`updateHostBackground`); a report later sets it again. The
  // observer sends twice after a load (`reportTwice`), so one that raced ahead of the load start is followed by another.
  if (_canvasColorTimer) {
    dispatch_source_cancel(_canvasColorTimer);
    _canvasColorTimer = nil;
  }
  if (_canvasColor && _canvasColorDocument != generation) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 20);
    __weak dispatch_source_t weakTimer = timer;
    dispatch_source_set_event_handler(timer, ^{
      DewBrowser* s = weakSelf;
      dispatch_source_t t = weakTimer;
      if (s && t && s->_canvasColorTimer == t) {
        dispatch_source_cancel(t);
        s->_canvasColorTimer = nil;
      }
      if (s && s->_documentGeneration == generation && s->_canvasColor && s->_canvasColorDocument != generation) {
        s->_canvasColor = nil;
        [s updateHostBackground];
      }
    });
    _canvasColorTimer = timer;
    dispatch_resume(timer);
  }
  if (_webContentsView.superview != _container || _compositorView.superview != _container) {
    [self tryReparent];
  }
}

- (void)onLoadError:(int)code text:(NSString*)text url:(NSURL*)url {
  _awaitingDocument = NO;  // the error page is what's shown now
  _errorCode = code;
  NSString* desc = text;
  if ([desc hasPrefix:@"net::"]) {
    desc = [desc substringFromIndex:5];
  }
  _errorDescription = desc;
  _failedURL = url;
  _failedLoadWasPost = _lastNavigationIsPost;  // the last main-frame navigation is the one that failed
  ++_loadFailureCount;
  [self notify:DewStateFieldLoading | [self resetMainContent]];
}

- (void)onMainFrameNavigationCancelled {
  [self.delegate browserDidCancelMainFrameNavigation:self];
}

- (void)onRenderProcessTerminated:(int)status {
  if (_discarded) {
    // Freed in place: no document to lose (the renderer it shared with another page went); it loads again when shown.
    Log("browser %ld: renderer gone while freed in place (status %d): not a crash", (long)_handleIdentifier, status);
    return;
  }
  // 6 is CEF 158's TS_EVICTED_FOR_MEMORY (named by number so CEF 156's headers, which lack it, still build).
  static const int kEvictedForMemory = 6;
  if (status == kEvictedForMemory && !_active && !_isCrashed) {
    // Ended for memory while hidden: freed, as Chrome discards such a tab instead of showing a sad tab; it loads again
    // when shown.
    Log("browser %ld: renderer evicted for memory while hidden: freed, reloads when shown", (long)_handleIdentifier);
    [self callOffPing];  // a page reported stuck before it was hidden isn't any more (the app's card goes)
    [self failLangSamples];
    [self failFieldScriptInstalls];
    [self failPasswordQueries];
    [self clearFieldTokenBindings];
    _mainRendererPID = 0;
    _mainRendererFrame.clear();
    _evictedForMemory = YES;
    _evictReloadAsked = NO;
    [self markDiscarded];
    return;
  }
  static NSString* const names[] = {@"abnormal",      @"killed",           @"crashed",           @"oom",
                                    @"launch-failed", @"integrity-failure", @"evicted-for-memory"};
  NSString* reason = (status >= 0 && status < 7) ? names[status] : [NSString stringWithFormat:@"status-%d", status];
  const int rendererPID = [self currentMainRendererPID];
  // Its renderer is one Dew ended; or, not knowing its pid, killed moments after Dew ended one (a page sharing it
  // whose answer hadn't come yet).
  if ((rendererPID && DewRendererEndedOnPurpose(rendererPID)) || (!rendererPID && status == 1 && DewRendererEndedRecently(2))) {
    reason = @"ended-stuck";  // RenderTermination.endedStuck: Dew ended it for a stuck page, maybe another one
  }
  Log("browser %ld: renderer gone (%s, pid %d)", (long)_handleIdentifier, reason.UTF8String, rendererPID);
  _isCrashed = YES;
  [self failLangSamples];
  [self failFieldScriptInstalls];
  [self failPasswordQueries];
  [self clearFieldTokenBindings];
  _capCamera = _capMic = _capScreen = NO;
  // Its stuck spell, if any, ends with it (the app forgets it at the crash).
  _pingID = 0;
  _inputSincePing = NO;
  ++_pingDeadline;
  _awaitingHangAnswer = _toldUnresponsive = NO;
  _mainRendererPID = 0;
  _mainRendererFrame.clear();
  _cefHangCallback = nullptr;
  if (_dividerResizeInFlight) {
    [self completeDividerResizeFrameWaitRendered:NO];
  }
  __weak DewBrowser* weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (s && !s->_closed) {
      [s.delegate browser:s renderProcessTerminated:reason];
    }
  });
  _isLoading = NO;
  _pendingFaviconURL = nil;
  ++_faviconFetchGen;
  [self updateLoadingPumpCount];
  _editableFrames.clear();
  _mediaFocusFrames.clear();
  _pendingAncestorArms.clear();
  _mediaFrames.clear();
  _isAudible = NO;
  // Its frames are gone, video and Picture in Picture with them (as when freed in place, -markDiscarded): nothing holds
  // captures back, and the camera / microphone / screen it was using are told as off.
  _hasVideo = NO;
  _hasPlayingVideo = NO;
  _topSampleRefreshHeldForVideo = NO;
  _hasProtectedVideo = NO;
  _isInPictureInPicture = NO;
  _isEditableFocused = NO;
  _isMediaFocused = NO;
  [self clearMediaSession];
  [self notify:DewStateFieldCrash | DewStateFieldLoading | DewStateFieldAudio | DewStateFieldMedia | DewStateFieldFocus |
               DewStateFieldCapture | [self resetMainContent]];
}

// MARK: Popups in the page (Chromium patch 0011)

- (BOOL)setPopupsInPage:(BOOL)on {
  const dew::PopupsInPageExports& e = dew::PopupsInPage();
  if (!e.hold) {
    return NO;
  }
  if (!on) {
    if (_popupsInPageHold > 0) {
      e.release(_popupsInPageHold);
    }
    _popupsInPageHold = 0;
    return YES;
  }
  if (_popupsInPageHold > 0) {
    return YES;
  }
  if (_closed || !_cefBrowser) {
    return NO;
  }
  const int hold = e.hold(_cefBrowser->GetIdentifier());
  _popupsInPageHold = hold > 0 ? hold : 0;
  return hold > 0;
}

// MARK: Page content (Chromium patch 0012)

namespace {
// The export's callbacks by number, with the browser that asked: one that comes after its browser closed finds nothing
// (the close answered it), and one Chromium never calls is answered at the close.
struct PageContentCallback {
  NSInteger browser = 0;
  void (^completion)(NSData*, double, NSString*) = nil;
};

std::map<intptr_t, PageContentCallback>& PageContentCallbacks() {
  static std::map<intptr_t, PageContentCallback> callbacks;
  return callbacks;
}

void PageContentDone(void* context, const char* data, size_t size, double ms, const char* error) {
  auto& callbacks = PageContentCallbacks();
  auto it = callbacks.find(reinterpret_cast<intptr_t>(context));
  if (it == callbacks.end()) {
    return;
  }
  void (^completion)(NSData*, double, NSString*) = it->second.completion;
  callbacks.erase(it);
  completion(data ? [NSData dataWithBytes:data length:size] : nil, ms, error ? (@(error) ?: @"page content failed") : nil);
}
}  // namespace

- (BOOL)pageContentWithFlags:(int)flags
                  completion:(void (^)(NSData* _Nullable, double, NSString* _Nullable))completion {
  const dew::PageContentExports& e = dew::PageContent();
  if (!e.get || _closed || !_cefBrowser) {
    return NO;
  }
  static intptr_t next = 0;
  const intptr_t number = ++next;
  PageContentCallbacks()[number] = {_handleIdentifier, [completion copy]};
  if (e.get(_cefBrowser->GetIdentifier(), flags, PageContentDone, reinterpret_cast<void*>(number)) != 1) {
    PageContentCallbacks().erase(number);
    return NO;
  }
  return YES;
}

// Page content asked for and not answered yet: answered now, so nothing waits on (or holds) a closed page.
- (void)failPageContent {
  auto& callbacks = PageContentCallbacks();
  std::vector<void (^)(NSData*, double, NSString*)> pending;
  for (auto it = callbacks.begin(); it != callbacks.end();) {
    if (it->second.browser == _handleIdentifier) {
      pending.push_back(it->second.completion);
      it = callbacks.erase(it);
    } else {
      ++it;
    }
  }
  for (auto completion : pending) {
    completion(nil, 0, @"the page closed");
  }
}

// MARK: Discard (Chromium patch 0009)

// Frees the hidden page in place: content drops its frames (and its renderer, once nothing else uses it) and keeps the
// history with each entry's page state (scroll position, form fields). The page loads its current entry again once
// shown (content's NavigationController::SetActive) or on -reloadIfDiscarded.
- (NSInteger)beforeUnloadHandlerState {
  if (_closed || !_cefBrowser) {
    return -1;
  }
  return dew::PageHasBeforeUnload(_cefBrowser->GetIdentifier());
}

- (BOOL)askBeforeUnload:(void (^)(BOOL leave))done {
  if (_closed || !_cefBrowser || _discarded || _isCrashed) {
    return NO;
  }
  const int identifier = _cefBrowser->GetIdentifier();
  if (!dew::AskBeforeUnload(identifier, done)) {
    return NO;
  }
  Log("browser %ld: asked before leaving", (long)_handleIdentifier);
  return YES;
}

- (BOOL)discard {
  const dew::PageDiscardExports& e = dew::PageDiscard();
  if (_closed || !_cefBrowser || !e.discard || _active || _isCrashed) {
    return NO;  // a crashed page has no renderer to free; it's reloaded when shown
  }
  if (_discarded) {
    return YES;
  }
  const int result = e.discard(_cefBrowser->GetIdentifier());
  if (result != 1) {
    Log("browser %ld: discard refused (%d)", (long)_handleIdentifier, result);
    return NO;
  }
  Log("browser %ld: discarded, history kept", (long)_handleIdentifier);
  [self markDiscarded];
  return YES;
}

// The page has no document until it loads again: per-document state goes, nothing is measured meanwhile.
- (void)markDiscarded {
  _discarded = YES;
  _awaitingDocument = YES;
  [self failLangSamples];
  [self failFieldScriptInstalls];
  [self failPasswordQueries];
  [self clearFieldTokenBindings];
  ++_documentGeneration;  // a capture of the freed document never lands on the page
  ++_topSamplePump;
  _topSampleWanted = NO;
  _thumbnailNeeded = NO;
  _isLoading = NO;
  _pendingFaviconURL = nil;
  ++_faviconFetchGen;
  [self updateLoadingPumpCount];
  _editableFrames.clear();
  _mediaFocusFrames.clear();
  _pendingAncestorArms.clear();
  _mediaFrames.clear();
  _isAudible = NO;
  _hasVideo = NO;
  _hasPlayingVideo = NO;
  _topSampleRefreshHeldForVideo = NO;
  _hasProtectedVideo = NO;
  _isInPictureInPicture = NO;
  _isEditableFocused = NO;
  _isMediaFocused = NO;
  [self clearMediaSession];
  _capCamera = _capMic = _capScreen = NO;
  // No main content either (a later answer about the freed document is dropped: its generation is gone).
  [self notify:DewStateFieldDiscard | DewStateFieldLoading | DewStateFieldAudio | DewStateFieldMedia | DewStateFieldFocus |
               DewStateFieldCapture | [self resetMainContent]];
}

// Discarded without -discard (Chromium patch 0009 turns Chrome's own discards off: a safety net).
- (BOOL)discardedElsewhere {
  const dew::PageDiscardExports& e = dew::PageDiscard();
  return _cefBrowser && !_closed && e.wasDiscarded && e.wasDiscarded(_cefBrowser->GetIdentifier()) == 1;
}

- (void)reloadIfDiscarded {
  const dew::PageDiscardExports& e = dew::PageDiscard();
  if (_discarded && _evictedForMemory && _cefBrowser && !_closed) {
    // The flag stays until the load starts (-endDiscard): a reload that doesn't start (a form resubmission declined)
    // is asked again the next time the page shows, not on every visibility sync meanwhile.
    if (_evictReloadAsked) {
      return;
    }
    _evictReloadAsked = YES;
    if (!_active) {
      // Asked while hidden: it counts for the show that follows in this turn (a switch asks just before it shows the
      // page), not for a later one (a `dew` command asked for a hidden page: if its reload didn't start, showing it
      // asks again).
      __weak DewBrowser* weakSelf = self;
      dispatch_async(dispatch_get_main_queue(), ^{
        DewBrowser* s = weakSelf;
        if (s && !s->_active) {
          s->_evictReloadAsked = NO;
        }
      });
    }
    [self clearError];  // an error the page had before it was freed isn't this load's
    _cefBrowser->Reload();
    return;
  }
  if (_discarded && _cefBrowser && !_closed && e.loadIfNecessary) {
    [self clearError];  // an error the page had before it was freed isn't this load's
    e.loadIfNecessary(_cefBrowser->GetIdentifier());
  }
}

// A navigation or a load started: the page has (or is getting) a document again.
- (void)endDiscard {
  _evictedForMemory = NO;
  if (_discarded) {
    _discarded = NO;
    [self notify:DewStateFieldDiscard];
  }
}

- (void)onMediaAccessVideo:(BOOL)video audio:(BOOL)audio {
  Log("browser %ld media access video=%d audio=%d granted=0x%lx", (long)_handleIdentifier, video, audio,
      (unsigned long)_grantedMedia);
  BOOL screen = video && (_grantedMedia & DewMediaScreenVideo);
  BOOL camera = video && ((_grantedMedia & DewMediaCamera) || !(_grantedMedia & DewMediaScreenVideo));
  BOOL mic = audio;
  if (!video) {
    _grantedMedia &= ~(DewMediaCamera | DewMediaScreenVideo);
  }
  if (!audio) {
    _grantedMedia &= ~(DewMediaMicrophone | DewMediaScreenAudio);
  }
  if (camera != _capCamera || mic != _capMic || screen != _capScreen) {
    _capCamera = camera;
    _capMic = mic;
    _capScreen = screen;
    [self notify:DewStateFieldCapture];
  }
}

- (void)noteMediaGranted:(DewMediaKinds)kinds {
  _grantedMedia |= kinds;
}

- (void)onStatusMessage:(NSString*)text {
  NSURL* url = text.length ? [NSURL URLWithString:text] : nil;
  if ((url == nil && _hoverURL == nil) || [url isEqual:_hoverURL]) {
    return;
  }
  _hoverURL = url;
  [self.delegate browser:self didHoverLink:url];
}

- (void)onPrompt:(DewPromptRequest*)request {
  id<DewBrowserDelegate> d = self.delegate;
  if (!d || _closed) {
    [request cancel];
    return;
  }
  if (request.kind == DewPromptKindMediaCapture) {
    [_pendingMediaPrompts addObject:request];
  }
  [d browser:self requestsPrompt:request];
}

- (DewNavigationPolicy)decidePolicyForURL:(NSURL*)url
                             isMainFrame:(BOOL)main
                             userGesture:(BOOL)gesture
                              isRedirect:(BOOL)redirect
                              transition:(NSString*)transition
                                  method:(NSString*)method
                                 hasBody:(BOOL)hasBody
                             backForward:(BOOL)backForward {
  id<DewBrowserDelegate> d = self.delegate;
  if (!d || !url) {
    return DewNavigationPolicyAllow;
  }
  // Read by the delegate during the call (`policyMethod`, `policyHasBody`): the request's method and body, so only a
  // main-frame GET without a body is loaded again in another engine (WebKit routing).
  _policyMethod = method.length ? method.uppercaseString : @"GET";
  _policyHasBody = hasBody;
  _policyIsBackForward = backForward;
  return [d browser:self
      decidePolicyForURL:DewBlockedPageShownURL(url) ?: url
             isMainFrame:main
             userGesture:gesture
              isRedirect:redirect
              transition:transition];
}

- (NSString*)policyMethod {
  return _policyMethod ?: @"GET";
}

- (BOOL)policyIsBackForward {
  return _policyIsBackForward;
}

- (BOOL)policyHasBody {
  return _policyHasBody;
}

// MARK: Renderer messages

static NSColor* ParseCSSColor(NSString* s) {
  if (!s.length) {
    return nil;
  }
  NSScanner* sc = [NSScanner scannerWithString:s];
  double r = 0, g = 0, b = 0, a = 1;
  if ([s hasPrefix:@"rgb"]) {
    NSCharacterSet* skip = [NSCharacterSet characterSetWithCharactersInString:@"rgba(), /"];
    sc.charactersToBeSkipped = skip;
    [sc scanDouble:&r];
    [sc scanDouble:&g];
    [sc scanDouble:&b];
    if (![sc scanDouble:&a]) {
      a = 1;
    }
    return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
  }
  if ([s hasPrefix:@"#"] && (s.length == 7 || s.length == 9)) {
    unsigned int v = 0;
    [[NSScanner scannerWithString:[s substringWithRange:NSMakeRange(1, 6)]] scanHexInt:&v];
    return [NSColor colorWithSRGBRed:((v >> 16) & 0xff) / 255.0 green:((v >> 8) & 0xff) / 255.0 blue:(v & 0xff) / 255.0 alpha:1];
  }
  return nil;
}

- (void)onProcessMessage:(const std::string&)name args:(CefRefPtr<CefListValue>)args frame:(CefRefPtr<CefFrame>)frame {
  std::string frameId = frame ? frame->GetIdentifier().ToString() : std::string();
  if (name == DEW_MSG_SCRIPT) {
    if (!args || args->GetSize() < 2) {
      return;
    }
    if (args->GetString(0).ToString() == "__dew.install" && frame && frame->IsMain() &&
        [ToURL(frame->GetURL()).host isEqualToString:@"chromewebstore.google.com"]) {
      [self webStoreInstallRequested:ToNS(args->GetString(1))];
      return;
    }
    // The media watcher's own report's name (DEW_MSG_MEDIA): never a page's `window.dew.postMessage`.
    const std::string msgName = args->GetString(0).ToString();
    if (msgName == "dew.protectedPlayback") {
      return;
    }
    const bool isFieldMsg = (msgName == "dew.passwords" || msgName == "dew.autofill");
    static constexpr size_t kMaxFieldBodyBytes = 8192;
    if (isFieldMsg) {
      // Bound body size BEFORE copying into std::string / NSString so hostile frames cannot trigger large allocations.
      const CefString rawBody = args->GetString(1);
      if (rawBody.empty() || rawBody.length() > kMaxFieldBodyBytes) {
        return;
      }
    }
    const std::string bodyRaw = args->GetString(1).ToString();
    if (isFieldMsg && (bodyRaw.empty() || bodyRaw.size() > kMaxFieldBodyBytes)) {
      return;
    }
    NSString* secOriginNS = (args->GetSize() >= 3) ? ToNS(args->GetString(2)) : nil;
    NSURL* origin = nil;
    if (isFieldMsg) {
      // Require a live frame whose committed HTML security origin (captured before page scripts ran) matches its
      // effective frame/ancestor URL origin, plus a valid renderer-owned 128-bit document-stream nonce.
      if (!frame || args->GetSize() < 4) {
        return;
      }
      const std::string docNonce = args->GetString(3).ToString();
      if (!DewIsValidHexNonce(docNonce)) {
        return;
      }
      NSString* frameUrlOrigin = DewOriginStringForFrame(frame);
      if (!secOriginNS.length || !frameUrlOrigin.length || ![secOriginNS isEqualToString:frameUrlOrigin]) {
        return;
      }
      origin = [NSURL URLWithString:secOriginNS];
      if (!origin) {
        return;
      }
      // Enforce full message shape, strict UTF-8 token syntax (rejecting embedded NULs), 1-token-per-frame ownership,
      // and 512-frame admission BEFORE mutating ownership maps or forwarding to Swift.
      NSData* bodyData = [NSData dataWithBytesNoCopy:(void*)bodyRaw.data() length:bodyRaw.size() freeWhenDone:NO];
      id parsed = [NSJSONSerialization JSONObjectWithData:bodyData options:0 error:nil];
      if (![parsed isKindOfClass:[NSDictionary class]]) {
        return;
      }
      NSDictionary* dict = (NSDictionary*)parsed;
      NSString* type = [dict[@"type"] isKindOfClass:[NSString class]] ? dict[@"type"] : nil;
      NSString* tok = [dict[@"token"] isKindOfClass:[NSString class]] ? dict[@"token"] : nil;
      std::string t;
      if (!type.length || !tok.length || !DewExtractStrictUTF8(tok, &t) || !DewIsValidPasswordToken(t)) {
        return;
      }
      const BOOL isPasswords = (msgName == "dew.passwords");
      if (isPasswords ? !DewIsValidPasswordMessage(dict, type) : !DewIsValidAutofillMessage(dict, type)) {
        return;
      }
      std::string secOriginStr;
      if (!DewExtractStrictUTF8(secOriginNS, &secOriginStr)) {
        return;
      }
      auto& tokenMap = isPasswords ? _passwordTokenFrames : _autofillTokenFrames;
      auto& frameMap = isPasswords ? _passwordFrameTokens : _autofillFrameTokens;
      NSString* channelName = isPasswords ? @"dew.passwords" : @"dew.autofill";
      const BOOL isRegistering =
          isPasswords
              ? ([type isEqualToString:@"fields"] || [type isEqualToString:@"focus"])
              : ([type isEqualToString:@"focus"] ||
                 ([type isEqualToString:@"cardFrame"] && [(NSArray*)dict[@"types"] count] > 0));
      if ([type isEqualToString:@"offset"]) {
        if (!frame->IsMain()) {
          return;
        }
      } else if ([type isEqualToString:@"reset"]) {
        auto pit = tokenMap.find(t);
        if (pit == tokenMap.end() || pit->second.frameId != frameId) {
          return;
        }
        auto fit = frameMap.find(frameId);
        if (fit != frameMap.end() && fit->second == t) {
          frameMap.erase(fit);
        }
        tokenMap.erase(pit);
      } else if ([type isEqualToString:@"blur"] || [type isEqualToString:@"hide"] || [type isEqualToString:@"key"]) {
        auto pit = tokenMap.find(t);
        if (pit == tokenMap.end() || pit->second.frameId != frameId ||
            pit->second.securityOrigin != secOriginStr || pit->second.docStreamNonce != docNonce) {
          return;
        }
      } else if (!isRegistering) {
        // submit / username / empty cardFrame: reject cross-frame or stale-stream spoofing without mutating bindings.
        auto pit = tokenMap.find(t);
        if (pit != tokenMap.end() &&
            (pit->second.frameId != frameId || pit->second.securityOrigin != secOriginStr ||
             pit->second.docStreamNonce != docNonce)) {
          return;
        }
      } else {
        auto pit = tokenMap.find(t);
        if (pit != tokenMap.end()) {
          if (pit->second.frameId != frameId || pit->second.securityOrigin != secOriginStr ||
              pit->second.docStreamNonce != docNonce) {
            return;
          }
        } else {
          struct RetiredToken {
            std::string token;
            std::string securityOrigin;
            bool isMainFrame;
          };
          std::vector<RetiredToken> retired;
          auto fit = frameMap.find(frameId);
          if (fit != frameMap.end()) {
            const std::string prevToken = fit->second;
            auto prevIt = tokenMap.find(prevToken);
            if (prevIt != tokenMap.end()) {
              retired.push_back({prevToken, prevIt->second.securityOrigin, prevIt->second.isMainFrame});
              tokenMap.erase(prevIt);
            }
            frameMap.erase(fit);
          }
          if (tokenMap.size() >= 512) {
            for (auto it = tokenMap.begin(); it != tokenMap.end();) {
              CefRefPtr<CefFrame> live = _cefBrowser ? _cefBrowser->GetFrameByIdentifier(it->second.frameId) : nullptr;
              if (!live || !live->IsValid()) {
                retired.push_back({it->first, it->second.securityOrigin, it->second.isMainFrame});
                auto deadFit = frameMap.find(it->second.frameId);
                if (deadFit != frameMap.end() && deadFit->second == it->first) {
                  frameMap.erase(deadFit);
                }
                it = tokenMap.erase(it);
              } else {
                ++it;
              }
            }
          }
          if (tokenMap.size() >= 512 && frame->IsMain()) {
            for (auto it = tokenMap.begin(); it != tokenMap.end(); ++it) {
              if (!it->second.isMainFrame && it->second.frameId != frameId) {
                retired.push_back({it->first, it->second.securityOrigin, it->second.isMainFrame});
                auto evFit = frameMap.find(it->second.frameId);
                if (evFit != frameMap.end() && evFit->second == it->first) {
                  frameMap.erase(evFit);
                }
                tokenMap.erase(it);
                break;
              }
            }
          }
          const bool admitted = tokenMap.size() < 512;
          if (admitted) {
            tokenMap[t] = FieldTokenBinding{frameId, secOriginStr, docNonce, frame->IsMain()};
            frameMap[frameId] = t;
          }
          for (const auto& r : retired) {
            NSString* resetBody =
                [NSString stringWithFormat:@"{\"type\":\"reset\",\"token\":\"%s\"}", r.token.c_str()];
            [self.delegate browser:self
                didReceiveScriptMessage:channelName
                                   body:resetBody
                                 origin:[NSURL URLWithString:ToNS(r.securityOrigin)]
                            isMainFrame:r.isMainFrame];
          }
          if (!admitted) {
            return;
          }
        }
      }
    } else if (!origin && frame) {
      NSURL* fu = ToURL(frame->GetURL());
      if (fu.scheme && fu.host) {
        NSURLComponents* c = [NSURLComponents new];
        c.scheme = fu.scheme;
        c.host = fu.host;
        c.port = fu.port;
        origin = c.URL;
      } else {
        origin = fu;
      }
    }
    NSString* bodyNS = ToNS(bodyRaw);
    [self.delegate browser:self
        didReceiveScriptMessage:ToNS(msgName)
                           body:bodyNS
                         origin:origin
                    isMainFrame:frame ? frame->IsMain() : YES];
  } else if (name == DEW_MSG_ARM_ANCESTORS) {
    // Nested cross-origin iframe offset relay (patch 0056): arm every intermediate non-main ancestor subframe in its
    // own renderer process and notify the child once all ancestors acknowledge so it re-posts its active offset.
    const int reqId = (args && args->GetSize() > 0) ? args->GetInt(0) : 0;
    std::vector<CefRefPtr<CefFrame>> ancestors;
    for (CefRefPtr<CefFrame> parent = frame ? frame->GetParent() : nullptr;
         parent && parent->IsValid() && !parent->IsMain();
         parent = parent->GetParent()) {
      ancestors.push_back(parent);
    }
    if (!ancestors.empty()) {
      if (_pendingAncestorArms.size() > 64) {
        _pendingAncestorArms.clear();
      }
      auto& pending = _pendingAncestorArms[{frameId, reqId}];
      pending.waiting.clear();
      pending.allArmed = true;
      for (const auto& anc : ancestors) {
        pending.waiting.insert(anc->GetIdentifier().ToString());
      }
      for (const auto& anc : ancestors) {
        CefRefPtr<CefProcessMessage> m = CefProcessMessage::Create(DEW_MSG_ARM_SUBFRAME);
        m->GetArgumentList()->SetInt(0, reqId);
        m->GetArgumentList()->SetString(1, frameId);
        anc->SendProcessMessage(PID_RENDERER, m);
      }
    }
  } else if (name == DEW_MSG_ARM_SUBFRAME_ACK) {
    if (args && args->GetSize() >= 2) {
      const int reqId = args->GetInt(0);
      const std::string childId = args->GetString(1).ToString();
      const bool armed = args->GetSize() >= 3 ? args->GetBool(2) : true;
      auto pit = _pendingAncestorArms.find({childId, reqId});
      if (pit != _pendingAncestorArms.end()) {
        if (!armed) {
          pit->second.allArmed = false;
        }
        pit->second.waiting.erase(frameId);
        if (pit->second.waiting.empty()) {
          const bool allArmed = pit->second.allArmed;
          _pendingAncestorArms.erase(pit);
          if (allArmed && _cefBrowser) {
            if (CefRefPtr<CefFrame> child = _cefBrowser->GetFrameByIdentifier(childId); child && child->IsValid()) {
              ++_remoteAncestorArmAcks;
              CefRefPtr<CefProcessMessage> done = CefProcessMessage::Create(DEW_MSG_ANCESTORS_ARMED);
              done->GetArgumentList()->SetInt(0, reqId);
              child->SendProcessMessage(PID_RENDERER, done);
            }
          }
        }
      }
    }
  } else if (name == DEW_MSG_FOCUS) {
    bool editable = args && args->GetSize() > 0 && args->GetBool(0);
    bool media = args && args->GetSize() > 1 && args->GetBool(1);
    if (editable) {
      _editableFrames.insert(frameId);
    } else {
      _editableFrames.erase(frameId);
    }
    if (media) {
      _mediaFocusFrames.insert(frameId);
    } else {
      _mediaFocusFrames.erase(frameId);
    }
    if (editable) {
      [self leaseExtensionsTyping:NO];
    }
    [self refreshFocusState];
  } else if (name == DEW_MSG_EDITED) {
    [self.delegate browserUserDidEdit:self];
  } else if (name == DEW_MSG_NATIVE_FORM_SIGNAL) {
    if (args && args->GetSize() >= 1) {
      NSString* state = ToNS(args->GetString(0));
      // 0026 v2's counters (renderer-wide, so new at nearly every document) are left out of the comparison: logged when
      // the rest changes, as on an engine without v2.
      NSString* (^head)(NSString*) = ^NSString*(NSString* s) {
        NSRange counters = [s rangeOfString:@"; signal v2 "];
        return counters.location == NSNotFound ? s : [s substringToIndex:counters.location];
      };
      if (!_nativeFormSignalRenderer || ![head(state) isEqualToString:head(_nativeFormSignalRenderer)]) {
        Log("engine: native form signal in the renderer: %s", state.UTF8String);
      }
      _nativeFormSignalRenderer = state;
    }
  } else if (name == DEW_MSG_PING) {
    CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
    if (args && args->GetSize() >= 2 && frame && main && frame->GetIdentifier().ToString() == main->GetIdentifier().ToString()) {
      [self learnMainRendererPID:args->GetInt(1) frame:frame];
      [self pingAnswered:args->GetInt(0)];
    }
  } else if (name == DEW_MSG_CONTENT) {
    // The main frame's document that was current when its commit's generation reached the renderer has reached
    // DOMContentLoaded: taken only from the current main frame, for the current generation, with no error shown.
    CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
    if (args && args->GetSize() >= 2 && frame && main && frame->GetIdentifier().ToString() == main->GetIdentifier().ToString()) {
      [self learnMainRendererPID:args->GetInt(1) frame:frame];
    }
    if (!args || args->GetSize() < 1 || !frame || !main || _awaitingDocument ||
        frame->GetIdentifier().ToString() != main->GetIdentifier().ToString() || args->GetInt(0) != (int)_contentGeneration) {
      return;  // (freed in place, no document committed since: the empty document's never counts)
    }
    [self mainContentLoaded];
  } else if (name == DEW_MSG_PROCESS) {
    if (!args || args->GetSize() < 2) {
      return;
    }
    // Kept even when it comes after its query gave up: the next query that times out on this frame counts it.
    const std::string frameID = frame ? frame->GetIdentifier().ToString() : std::string();
    if (frame && args->GetInt(1) > 1) {
      _framePIDs[frameID] = args->GetInt(1);
    }
    auto it = _processQueries.find(args->GetInt(0));
    if (it == _processQueries.end()) {
      return;
    }
    it->second.pids.insert(args->GetInt(1));
    if (frame) {
      it->second.answered.insert(frameID);
    }
    if (it->second.pending > 0 && --it->second.pending == 0) {
      [self finishProcessQuery:args->GetInt(0)];
    }
  } else if (name == DEW_MSG_LANG_SAMPLE) {
    CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
    if (args && args->GetSize() >= 3 && frame && main &&
        frame->GetIdentifier().ToString() == main->GetIdentifier().ToString()) {
      const bool ok = args->GetBool(1);
      [self finishLangSampleQuery:args->GetInt(0) text:ok ? ToNS(args->GetString(2)) : nil];
    }
  } else if (name == DEW_MSG_INSTALL_FIELD_SCRIPT) {
    CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
    if (args && args->GetSize() >= 1 && frame && main &&
        frame->GetIdentifier().ToString() == main->GetIdentifier().ToString()) {
      [self finishFieldScriptInstall:args->GetInt(0)];
    }
  } else if (name == DEW_MSG_PASSWORD_STREAM || name == DEW_MSG_PASSWORD_DISPATCH) {
    if (args && args->GetSize() >= 3 && frame) {
      const bool ok = args->GetBool(1);
      [self finishPasswordQuery:args->GetInt(0) fromFrame:frameId result:ok ? ToNS(args->GetString(2)) : nil];
    }
  } else if (name == DEW_MSG_AUTOFILL_DISPATCH) {
    if (args && args->GetSize() >= 2 && frame) {
      const BOOL wrote = (args->GetSize() >= 3) ? args->GetBool(2) : NO;
      const BOOL unanswered = (args->GetSize() >= 4) ? args->GetBool(3) : NO;
      [self finishAutofillQuery:args->GetInt(0) fromFrame:frameId accepted:args->GetBool(1) wrote:wrote unanswered:unanswered];
    }
  } else if (name == DEW_MSG_FIELD_RETIRE) {
    if (args && args->GetSize() >= 1 && frame && !frame->IsMain()) {
      const std::string oldNonce = args->GetString(0).ToString();
      [self retireFieldFrame:frameId matchingNonce:oldNonce isPasswords:YES];
      [self retireFieldFrame:frameId matchingNonce:oldNonce isPasswords:NO];
      if (args->GetSize() >= 2) {
        const std::string retNonce = args->GetString(1).ToString();
        if (!retNonce.empty() && retNonce != oldNonce) {
          [self retireFieldFrame:frameId matchingNonce:retNonce isPasswords:YES];
          [self retireFieldFrame:frameId matchingNonce:retNonce isPasswords:NO];
        }
      }
    }
  } else if (name == DEW_MSG_RESIZE_ACK) {
    if (args && args->GetSize() >= 1 && args->GetInt(0) == _dividerResizeSeq) {
      const BOOL rendered = args->GetSize() > 1 ? args->GetBool(1) : YES;
      [self completeDividerResizeFrameWaitRendered:rendered];
    }
  } else if (name == DEW_MSG_PAGE_WIDTH_FIT) {
    CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
    if (!args || args->GetSize() != 9 || ![self pageWidthFitFrameIsCurrent:main] || !frame || !frame->IsValid() ||
        frameId != main->GetIdentifier().ToString() ||
        args->GetInt(0) != _pageWidthFitTicket) {
      return;
    }
    const int query = args->GetInt(1);
    const bool observing = args->GetBool(7);
    if (!query) {
      if (!observing) {  // pagehide disconnected the renderer's observer and released its context
        [self clearPageWidthFitReply];
        _pageWidthFitFrame = nullptr;
      } else if ([self.delegate respondsToSelector:@selector(browserPageWidthFitRendererLayoutChanged:)]) {
        [self.delegate browserPageWidthFitRendererLayoutChanged:self];
      }
    } else if (query == _pageWidthFitQuery) {
      auto reply = _pageWidthFitReply;
      [self clearPageWidthFitReply];
      if (!observing) {
        _pageWidthFitFrame = nullptr;  // clean page: no renderer watch to retire on hide
      }
      const auto status = static_cast<DewPageWidthFitReading>(args->GetInt(2));
      if (reply) {
        reply(status, args->GetInt(3), args->GetInt(4), args->GetInt(8), args->GetDouble(5), args->GetBool(6));
      }
    }
  } else if (name == DEW_MSG_MEDIA) {
    if (!args || args->GetSize() < 3) {
      return;
    }
    const bool hasVideo = args->GetBool(1);
    const bool playingVideo = args->GetSize() > 7 ? args->GetBool(7) : hasVideo;
    _mediaFrames[frameId] = {args->GetBool(0), hasVideo, args->GetBool(2), args->GetSize() > 3 && args->GetBool(3),
                             playingVideo};
    [self recomputeMedia];
    // What kept the page's media from playing (kMediaObserver: an element's error, a key system's refusal), with the
    // frame's site. A private page's stays out of the log.
    if (args->GetSize() > 5 && !IsOffTheRecord(self, _cefBrowser)) {
      const std::string error = args->GetString(5).ToString();
      if (!error.empty()) {
        NSURL* url = frame ? ToURL(frame->GetURL()) : nil;
        Log("media error (%s): %s", (url.host ?: @"?").UTF8String, error.c_str());
      }
    }
    // Protected playback's failure (kMediaObserver), as the WebKit page's watcher sends it: the app's WebKit routing
    // judges it (`ProtectedPlaybackReport.messageName`). Private pages too (nothing of it is logged).
    if (args->GetSize() > 6) {
      const std::string drm = args->GetString(6).ToString();
      if (!drm.empty() && drm.size() < 4096) {
        [self.delegate browser:self
            didReceiveScriptMessage:@"dew.protectedPlayback"
                               body:ToNS(drm)
                             origin:frame ? ToURL(frame->GetURL()) : nil
                        isMainFrame:frame ? frame->IsMain() : YES];
      }
    }
    const std::string session = args->GetSize() > 4 ? args->GetString(4).ToString() : std::string();
    if (session.empty()) {
      _mediaSessionFrames.erase(frameId);
    } else {
      MediaSessionFrame& f = _mediaSessionFrames[frameId];
      const bool playing = session.rfind("{\"p\":1", 0) == 0;  // as the observer writes it (JSON.stringify, "p" first)
      if (playing && !f.playing) {
        f.started = ++_mediaSessionStarts;
      }
      f.playing = playing;
      f.json = session;
    }
    [self recomputeMediaSession];
  } else if (name == DEW_MSG_COLORS) {
    // A freed page's empty document (still in a renderer another page uses) reports too: never its colors.
    if (!args || args->GetSize() < 2 || (frame && !frame->IsMain()) || _awaitingDocument) {
      return;
    }
    // Only the current main frame's, and of one document: the first report taken since the main frame's load start
    // binds its document's id, and a report of another (a page just left: its timer firing after the next one's load
    // start) is dropped whole, theme, scroll and signature too.
    CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
    NSString* doc = args->GetSize() > 13 ? ToNS(args->GetString(13)) : @"";
    if ((frame && main && frame->GetIdentifier().ToString() != main->GetIdentifier().ToString()) ||
        (doc.length && _colorDocument && ![doc isEqualToString:_colorDocument])) {
      return;
    }
    if (doc.length && !_colorDocument) {
      _colorDocument = doc;
    }
    ++_pageColorReportCount;
    if (args->GetSize() > 8 && args->GetString(8).ToString() == "dirty") {
      const NSTimeInterval now = DewUptime();
      if (now - _lastDirtyAt > 1.0) {
        _topChurnSince = now;
        _topChurnInterval = 1.0;  // a new run of changes starts at a capture a second
      }
      _topDynamicRefreshUnchanged = 0;
      _lastDirtyAt = now;
      if ([self topChurning]) {
        // Changing all the time: sampled at the capture limit as it goes (see topChurning), and verified once it stops.
        const NSUInteger check = ++_churnEndCheck;
        const NSUInteger document = _documentGeneration;
        __weak DewBrowser* weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          DewBrowser* s = weakSelf;
          if (s && s->_churnEndCheck == check && s->_documentGeneration == document && ![s topChurning]) {
            [s requestTopSample:0];
          }
        });
        return;
      }
      // Something at the page's top just changed: a capture under way is stale, and none is taken until the new
      // signature arrives (within 250 ms) and says whether one is needed.
      ++_activityGeneration;
      _topDirty = YES;
      _topDirtyAt = now;
      // Its report is due within 250 ms; should it never come, the flag lapses (see topSamplingAllowed).
      if (_topDirtyTimer) {
        dispatch_source_cancel(_topDirtyTimer);
        _topDirtyTimer = nil;
      }
      const NSUInteger generation = _documentGeneration;
      dispatch_source_t dirtyTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
      dispatch_source_set_timer(dirtyTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.05 * NSEC_PER_SEC)),
                                DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 20);
      __weak DewBrowser* weakSelf = self;
      __weak dispatch_source_t weakTimer = dirtyTimer;
      dispatch_source_set_event_handler(dirtyTimer, ^{
        DewBrowser* s = weakSelf;
        dispatch_source_t t = weakTimer;
        if (s && t && s->_topDirtyTimer == t) {
          dispatch_source_cancel(t);
          s->_topDirtyTimer = nil;
        }
        if (s && s->_documentGeneration == generation) {
          [s pumpTopSample];
        }
      });
      _topDirtyTimer = dirtyTimer;
      dispatch_resume(dirtyTimer);
      return;
    }
    NSColor* theme = ParseCSSColor(ToNS(args->GetString(0)));
    NSColor* bg = ParseCSSColor(ToNS(args->GetString(1)));
    if (args->GetSize() > 2) {
      NSString* mime = ToNS(args->GetString(2));
      if (mime.length && ![mime isEqualToString:_contentMIMEType]) {
        _contentMIMEType = mime;
        [self notify:DewStateFieldLoading];
      }
    }
    if (args->GetSize() > 3) {
      const double gutter = ToNS(args->GetString(3)).doubleValue;
      _scrollbarGutter = std::isfinite(gutter) ? MAX(-200.0, MIN(200.0, gutter)) : 0;
    }
    BOOL changed = ![theme isEqual:_themeColor] || ![bg isEqual:_pageBackgroundColor];
    // The default canvas (the page sets no background): Magic's fallback; the band never takes it.
    const BOOL bgDefault = args->GetSize() > 10 && args->GetString(10).ToString() == "0";
    changed |= bgDefault != _pageBackgroundDefault;
    _pageBackgroundDefault = bgDefault;
    BOOL wanted = NO;
    if (args->GetSize() > 4) {
      const BOOL scrolled = args->GetString(4).ToString() == "0";
      const BOOL settled = args->GetSize() <= 5 || args->GetString(5).ToString() != "0";
      NSString* signature = args->GetSize() > 6 ? ToNS(args->GetString(6)) : @"";
      const BOOL reusable = args->GetSize() > 7 && args->GetString(7).ToString() == "1";
      if (!_scrollStateKnown || scrolled != _pageScrolledFromTop || settled != _pageScrollSettled ||
          (signature.length && ![signature isEqualToString:_topSignature ?: @""] && ![self topChurning])) {
        ++_activityGeneration;  // moved, or the top changed: a capture under way is stale
      }
      if (_scrollStateKnown && (scrolled != _pageScrolledFromTop || settled != _pageScrollSettled)) {
        _lastScrollEventAt = DewUptime();
      }
      if (_pageScrolledFromTop && !scrolled) {
        _topDynamicRefreshUnchanged = 0;
      }
      changed |= scrolled != _pageScrolledFromTop;
      _pageScrolledFromTop = scrolled;
      // What's under the bar. At the top, the key of what's there (taken with the next capture). Scrolled, the key of
      // what's under the bar now and its color once it's settled under it: the accepted capture's key again means its
      // look is what's there (a header still in view, a sticky one); else the color; else unknown. The band follows it
      // as the page moves.
      NSString* key = args->GetSize() > 9 ? ToNS(args->GetString(9)) : @"";
      NSString* agreed = args->GetSize() > 11 ? ToNS(args->GetString(11)) : @"";
      BOOL underTop = NO;
      NSColor* underColor = nil;
      if (!scrolled) {
        if (key.length) {
          _topKey = key;
        }
      } else {
        underTop = key.length > 0 && [key isEqualToString:_acceptedTopKey ?: @""];
        underColor = underTop ? nil : ParseCSSColor(agreed);
      }
      if (underTop != _underBarTop || !(underColor == _underBarColor || [underColor isEqual:_underBarColor])) {
        _underBarTop = underTop;
        _underBarColor = underColor;
        changed = YES;
      }
      // A scroll that ended: told on its own field (the colors above are unchanged by it).
      const BOOL scrollEnded = _scrollStateKnown && settled && !_pageScrollSettled;
      if (scrollEnded) {
        ++_scrollSettles;
      }
      _pageScrollSettled = settled;
      _scrollStateKnown = YES;
      if (_loadEndRecaptureTimer && _topEdgeSampled && !_topEdgeProvisional && _loadEndAt > 0 && _acceptedAt >= _loadEndAt) {
        dispatch_source_cancel(_loadEndRecaptureTimer);
        _loadEndRecaptureTimer = nil;
      }
      if (scrollEnded) {
        [self notify:DewStateFieldScroll];
      }
      _topDirty = NO;
      if (_topDirtyTimer) {
        dispatch_source_cancel(_topDirtyTimer);
        _topDirtyTimer = nil;
      }
      if (signature.length) {
        if (![signature isEqualToString:_topSignature ?: @""]) {
          _topDynamicRefreshUnchanged = 0;
        }
        _topSignature = signature;
        _topReusable = reusable;
      }
      // Settled at the top: measure, unless the accepted measurement still stands for what's there now.
      if (!scrolled && settled && signature.length > 0) {
        // Changing all the time: measured as it goes, whatever the last report happened to see.
        wanted = [self topChurning] || ![self acceptedMeasurementStands];
        if (!wanted) {
          ++_topSampleReuses;  // back at the top, nothing changed there: the shown look stands, no capture
        }
      }
    } else {
      wanted = YES;
    }
    _themeColor = theme;
    _pageBackgroundColor = bg;
    if (NSColor* canvas = args->GetSize() > 12 ? ParseCSSColor(ToNS(args->GetString(12))) : nil) {
      _canvasColor = canvas;
      _canvasColorDocument = _documentGeneration;
      if (_canvasColorTimer) {
        dispatch_source_cancel(_canvasColorTimer);
        _canvasColorTimer = nil;
      }
      [self updateHostBackground];
    }
    if (changed) {
      [self notify:DewStateFieldColors];
    }
    if (wanted) {
      [self requestTopSample:(!_isLoading && _topEdgeSampled) ? 0.03 : 0.2];
    } else {
      [self pumpTopSample];
    }
  } else if (name == "dew.framedetached") {
    [self retireFieldFrame:frameId isPasswords:YES];
    [self retireFieldFrame:frameId isPasswords:NO];
    bool changed = _editableFrames.erase(frameId) > 0;
    changed = _mediaFocusFrames.erase(frameId) > 0 || changed;
    for (auto pit = _pendingAncestorArms.begin(); pit != _pendingAncestorArms.end();) {
      if (pit->first.first == frameId) {
        pit = _pendingAncestorArms.erase(pit);
      } else {
        if (pit->second.waiting.erase(frameId) > 0) {
          pit->second.allArmed = false;
        }
        if (pit->second.waiting.empty()) {
          pit = _pendingAncestorArms.erase(pit);
        } else {
          ++pit;
        }
      }
    }
    if (_mediaFrames.erase(frameId)) {
      [self recomputeMedia];
    }
    if (_mediaSessionFrames.erase(frameId)) {
      [self recomputeMediaSession];
    }
    if (changed) {
      [self refreshFocusState];
    }
  } else if (name == "dew.docpip") {
    _docPiP = YES;
    [self notify:DewStateFieldMedia];
  } else if (name == "dew.docpip.closed") {
    _docPiP = NO;
    [self notify:DewStateFieldMedia];
  } else if (name == "dew.renderviewready") {
    // A new renderer hosts this browser (crash reload / process swap): make sure it has current scripts.
    if (_webContentsView.superview != _container) {
      [self tryReparent];
    }
  } else if (name == "dew.autoresize") {
    // Hosted extension popups size themselves to their content.
    if (args && args->GetSize() >= 2) {
      _autoSize = NSMakeSize(args->GetInt(0), args->GetInt(1));
      [self notify:DewStateFieldPreferredSize];
    }
  }
}

- (void)recomputeMedia {
  bool audible = false, video = false, pip = false, protectedVideo = false, playingVideo = false;
  for (auto& it : _mediaFrames) {
    audible |= it.second[0];
    video |= it.second[1];
    pip |= it.second[2];
    protectedVideo |= it.second[3];
    playingVideo |= it.second[4];
  }
  DewStateFields f = 0;
  if (_isAudible != audible) {
    _isAudible = audible;
    f |= DewStateFieldAudio;
  }
  const BOOL protectedEnded = _hasProtectedVideo && !protectedVideo;
  const BOOL videoStarted = !_hasPlayingVideo && playingVideo;
  const BOOL videoEnded = _hasPlayingVideo && !playingVideo;
  _hasPlayingVideo = playingVideo;
  if (_hasVideo != video || _isInPictureInPicture != pip || _hasProtectedVideo != protectedVideo || videoStarted || videoEnded) {
    _hasVideo = video;
    _isInPictureInPicture = pip;
    _hasProtectedVideo = protectedVideo;
    f |= DewStateFieldMedia;
  }
  if (f) {
    [self notify:f];
  }
  if (videoStarted) {
    if (_topSampleRefreshArmed) {
      _topSampleRefreshHeldForVideo = YES;
      _topSampleRefreshArmed = NO;
    }
    ++_topSampleRefresh;  // stop periodic 5 s top-strip copies while video plays
  } else if (videoEnded) {
    const BOOL held = _topSampleRefreshHeldForVideo;
    _topSampleRefreshHeldForVideo = NO;
    const double age = _acceptedAt > 0 ? (DewUptime() - _acceptedAt) : kTopSampleDynamicRefresh;
    switch (dew::VideoPauseTopSampleAction(held, _topEdgeSampled, _acceptedReusable, _topSampleWanted, _active,
                                          _ghostVisible, age, kTopSampleDynamicRefresh)) {
      case dew::TopSampleVideoResumeAction::kNone:
        break;
      case dew::TopSampleVideoResumeAction::kSampleSoon:
        [self requestTopSample:0.25];
        break;
      case dew::TopSampleVideoResumeAction::kArmRefresh:
        [self armTopSampleRefresh];
        break;
    }
  }
  if (protectedEnded) {
    [self pumpTopSample];  // a measurement held while it was there
    if (!_topSampleWanted) {
      [self pumpThumbnailIfNeeded];
    }
  }
}

/// The session reported for the page: of the frames that have one, the one playing (the latest to start when several
/// do), else the one that played last.
- (void)recomputeMediaSession {
  std::string chosen;
  const MediaSessionFrame* best = nullptr;
  for (auto& it : _mediaSessionFrames) {
    const MediaSessionFrame& f = it.second;
    if (!best || (f.playing != best->playing ? f.playing : f.started > best->started)) {
      best = &f;
      chosen = it.first;
    }
  }
  NSString* title = @"";
  NSString* artist = @"";
  NSString* document = @"";
  BOOL playing = NO, next = NO, previous = NO, video = NO;
  if (best) {
    NSData* data = [NSData dataWithBytes:best->json.data() length:best->json.size()];
    NSDictionary* info = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([info isKindOfClass:[NSDictionary class]]) {
      playing = [info[@"p"] respondsToSelector:@selector(boolValue)] && [info[@"p"] boolValue];
      next = [info[@"n"] respondsToSelector:@selector(boolValue)] && [info[@"n"] boolValue];
      previous = [info[@"v"] respondsToSelector:@selector(boolValue)] && [info[@"v"] boolValue];
      // A video of the main frame's document: where `-togglePictureInPicture` looks (a frame's video isn't offered).
      CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
      video = [info[@"c"] respondsToSelector:@selector(boolValue)] && [info[@"c"] boolValue] && main &&
              main->GetIdentifier().ToString() == chosen;
      if ([info[@"t"] isKindOfClass:[NSString class]]) {
        title = info[@"t"];
      }
      if ([info[@"a"] isKindOfClass:[NSString class]]) {
        artist = info[@"a"];
      }
      if ([info[@"d"] isKindOfClass:[NSString class]]) {
        document = info[@"d"];
      }
    }
  }
  _mediaSessionDocument = [document copy];
  if (chosen == _mediaSessionFrame && playing == _mediaSessionPlaying && next == _mediaSessionCanGoNext &&
      previous == _mediaSessionCanGoPrevious && video == _mediaSessionHasVideo && [title isEqualToString:_mediaSessionTitle ?: @""] &&
      [artist isEqualToString:_mediaSessionArtist ?: @""]) {
    return;
  }
  _mediaSessionFrame = chosen;
  _mediaSessionPlaying = playing;
  _mediaSessionCanGoNext = next;
  _mediaSessionCanGoPrevious = previous;
  _mediaSessionHasVideo = video;
  _mediaSessionTitle = [title copy];
  _mediaSessionArtist = [artist copy];
  [self notify:DewStateFieldMediaSession];
}

/// The page's frames are gone (crashed, freed in place): no session. The caller notifies.
- (void)clearMediaSession {
  _mediaSessionFrames.clear();
  if (_mediaSessionFrame.empty()) {
    return;
  }
  _mediaSessionFrame.clear();
  _mediaSessionPlaying = _mediaSessionCanGoNext = _mediaSessionCanGoPrevious = _mediaSessionHasVideo = NO;
  _mediaSessionTitle = nil;
  _mediaSessionArtist = nil;
  _mediaSessionDocument = nil;
  [self notify:DewStateFieldMediaSession];
}

- (void)mediaControl:(NSString*)action {
  if (!_cefBrowser || _mediaSessionFrame.empty() || action.length == 0) {
    return;
  }
  CefRefPtr<CefFrame> frame = _cefBrowser->GetFrameByIdentifier(_mediaSessionFrame);
  if (!frame || !frame->IsValid()) {
    return;
  }
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_MEDIA_CONTROL);
  msg->GetArgumentList()->SetString(0, action.UTF8String);
  msg->GetArgumentList()->SetString(1, (_mediaSessionDocument ?: @"").UTF8String);
  frame->SendProcessMessage(PID_RENDERER, msg);
}

// MARK: Page top color ("Magic" theme)

// Samples the top 4 CSS pixels of the rendered page via CDP Page.captureScreenshot and reports the dominant color if
// the strip is (nearly) uniform, like WebKit's _sampledPageTopColor (min height 2, max difference 5). Falls back to
// the page's computed background.
// No `clip`: with a clip, Chromium's PageHandler resizes the page's view to clip × scale for the capture
// (RenderWidgetHostView::SetSize — the page saw a W/2 × 2 viewport, relaid out and flickered on every page open and
// tab switch, and our content-fill "corrected" the RWHV frame mid-capture). The whole surface
// is captured instead (fast PNG) and the strip is cropped and analyzed off the main thread.
// The page's top color is the top of the document, measured only once the page has settled
// there: at its top, its scrolling done (the renderer), no wheel / trackpad / momentum input in its window for a moment
// (a fling into the top rubber-bands while the page already reports offset 0), its width and zoom settled, and nothing at
// the top mid-change. A due measurement (`_topSampleWanted`) waits for all of that, through discarded captures too.
// Never while the page has protected video (EME: Widevine on Crunchyroll, Netflix…), playing or paused: a capture is a
// copy request on the page's surface, and for the frame it's taken from (the one on screen) Chromium draws the video into
// the page instead of on its own protected layer, so the video blinks at every capture (seen 2026-11-02: Crunchyroll's
// player flickering; its logo's SVG at the top made the top "dynamic", verified every 5 s). The band keeps its look.
// Scroll input reaching the page: its host window's and, before or around reparenting, Chromium's own (ghost) window's.
- (DewScrollInputState)scrollInput {
  DewScrollInputState host = DewScrollInputForWindow(_hostView.window);
  if (!_ghostNSWindow || _ghostNSWindow == _hostView.window) {
    return host;
  }
  const DewScrollInputState ghost = DewScrollInputForWindow(_ghostNSWindow);
  host.lastInput = MAX(host.lastInput, ghost.lastInput);
  host.gestureActive = host.gestureActive || ghost.gestureActive;
  host.momentumActive = host.momentumActive || ghost.momentumActive;
  host.generation += ghost.generation;
  return host;
}

- (BOOL)topSamplingAllowed {
  return _scrollStateKnown && !_pageScrolledFromTop && _pageScrollSettled &&
         (!_topDirty || DewUptime() - _topDirtyAt > 1.0 || [self topChurning]);
}

// The page's top has been changing without a pause for over a second (an animated header, a ticker): waiting for it to
// be still would never end, so changes there neither hold nor void captures; it is measured at the capture limit (once a
// second) as it goes, each capture a moment old at most. Isolated changes keep the immediate invalidation.
- (BOOL)topChurning {
  const NSTimeInterval now = DewUptime();
  return _lastDirtyAt > 0 && now - _lastDirtyAt < 1.0 && now - _topChurnSince >= 1.0;
}

// The accepted measurement still stands for the page as it is: same signature of what's under its top edge, nothing
// there that can change pixels without changing styles (then and now), same width and zoom, and recent enough.
- (BOOL)acceptedMeasurementStands {
  return _topEdgeSampled && !_topEdgeProvisional && _acceptedSignature && [_acceptedSignature isEqualToString:_topSignature ?: @""] &&
         _acceptedReusable && _topReusable && DewUptime() - _acceptedAt < TopSampleReuseForSeconds() &&
         fabs(_hostView.bounds.size.width - _topEdgeWidth) < 0.5 && fabs(_zoomLevel - _topEdgeZoom) <= 0.0001 &&
         (_hostView.window.backingScaleFactor ?: 1) == _acceptedBacking && _scrollbarGutter == _acceptedGutter;
}

// On tab switch (setVisible:YES), a dynamic top (image/SVG/logo) still stands within kTopSampleDynamicRefresh while
// its signature and geometry match, avoiding a redundant 0.35 s recapture on rapid switches while armTopSampleRefresh
// still verifies it on schedule. Scroll-back to the top keeps acceptedMeasurementStands (verifies dynamic tops).
- (BOOL)acceptedMeasurementStandsForShow {
  if (_loadEndAt > 0 && _acceptedAt < _loadEndAt) {
    return NO;
  }
  if ([self acceptedMeasurementStands]) {
    return YES;
  }
  return _topEdgeSampled && _scrollStateKnown && !_pageScrolledFromTop && _pageScrollSettled &&
         _acceptedSignature && [_acceptedSignature isEqualToString:_topSignature ?: @""] &&
         DewUptime() - _acceptedAt < kTopSampleDynamicRefresh &&
         fabs(_hostView.bounds.size.width - _topEdgeWidth) < 0.5 && fabs(_zoomLevel - _topEdgeZoom) <= 0.0001 &&
         (_hostView.window.backingScaleFactor ?: 1) == _acceptedBacking && _scrollbarGutter == _acceptedGutter;
}

// Asks for a measurement no earlier than `delay` from now (a first frame to paint, a page just shown).
- (void)requestTopSample:(double)delay {
  if (kNoTopSample) {
    return;
  }
  _topSampleWanted = YES;
  _topSampleNotBefore = MAX(_topSampleNotBefore, DewUptime() + delay);
  [self pumpTopSample];
}

- (void)scheduleTopColorSample:(double)delay {
  [self requestTopSample:delay];
}

// Takes the due measurement if everything allows it now; otherwise arms the one deadline at which the time-based
// conditions clear (scrolling, the top's state and the page being shown re-run this when they change).
- (void)pumpTopSample {
  if (kNoTopSample) {
    return;
  }
  if (!_topSampleWanted || _closed || _awaitingDocument || !_active || !_ghostVisible || _topSampleInFlight ||
      ![self topSamplingAllowed]) {
    return;
  }
  if (_hasProtectedVideo) {
    ++_topSampleProtectedHolds;  // still due: taken once the page has no protected video (-recomputeMedia)
    return;
  }
  // The window's shell is sliding (focus mode, the sidebar, split screen, the side panel) or in a live window resize:
  // defer surface copies until motion/resize settles (NSWindowDidEndLiveResizeNotification / +setGhostMovesHeld:forWindow:).
  if (_dividerResizeActive ||
      (_hostView.window && ([GhostMovesHeldWindows() containsObject:_hostView.window] || _hostView.window.inLiveResize))) {
    ++_topSampleMotionHolds;  // counts pumps held, not captures: one slide can count several
    return;
  }
  const NSTimeInterval now = DewUptime();
  // Hold the initial top-strip copy while the page is actively loading (up to 1.2 s — past normal page loadEnd while
  // still landing inside TabRuntime.toolbarHoldDuration = 1.5 s) so Viz surface copies never contend with active page
  // loads. onLoadingState:NO pumps immediately when loading ends.
  const NSTimeInterval loadHold = 1.2;
  if (_isLoading && _documentCommittedAt > 0 && now - _documentCommittedAt < loadHold) {
    const NSTimeInterval waitUntil = _documentCommittedAt + loadHold;
    const NSUInteger pump = ++_topSamplePump;
    __weak DewBrowser* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((waitUntil - now) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      DewBrowser* s = weakSelf;
      if (s && s->_topSamplePump == pump) {
        [s pumpTopSample];
      }
    });
    return;
  }
  // One full-surface capture a second; less often amid churn that changes nothing (DewTopSampleBackoff.h).
  const double interval = [self topChurning] ? MAX(1.0, _topChurnInterval) : 1.0;
  NSTimeInterval readyAt = MAX(_topSampleNotBefore, _lastTopSampleTime + interval);
  readyAt = MAX(readyAt, _lastWidthChangeTime + kTopSampleWidthSettle);
  const DewScrollInputState input = [self scrollInput];
  if (input.lastInput > 0) {
    readyAt = MAX(readyAt, input.lastInput + kTopSampleInputSettle);
    if ((input.gestureActive || input.momentumActive) && now - input.lastInput < kTopSampleInputStale) {
      readyAt = MAX(readyAt, now + 0.25);  // fingers on the trackpad or momentum running: look again shortly
    }
    if (readyAt == input.lastInput + kTopSampleInputSettle && readyAt > now) {
      ++_topSampleInputDeferrals;
    }
  }
  if (readyAt > now + 0.001) {
    const NSUInteger pump = ++_topSamplePump;
    __weak DewBrowser* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((readyAt - now) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      DewBrowser* s = weakSelf;
      if (s && s->_topSamplePump == pump) {
        [s pumpTopSample];
      }
    });
    return;
  }
  _topSampleWanted = NO;
  _topSampleNotBefore = 0;
  [self sampleTopColor];
}

// Verifies the accepted measurement after a while, if the page is still shown at its top (else when it gets back there).
// Static reusable tops are already invalidated by kColorObserver on DOM/style/scroll/resize changes, so they need no
// periodic idle capture. Dynamic tops run up to two 5 s verification captures (catching late heroes and satisfying
// scroll-back verification) before stopping at idle (kColorObserver still resamples on real DOM/style/scroll changes),
// and pause periodic verification while video is actively playing so live video frames never keep the 5 s copy loop alive.
- (void)armTopSampleRefresh {
  static constexpr double kBackoff[] = {kTopSampleDynamicRefresh, kTopSampleDynamicRefresh};
  constexpr size_t kMaxUnchanged = sizeof(kBackoff) / sizeof(kBackoff[0]);
  if (!dew::ShouldArmPeriodicTopSampleRefresh(_acceptedReusable, _hasPlayingVideo, _topDynamicRefreshUnchanged,
                                             kMaxUnchanged)) {
    if (_hasPlayingVideo && !_acceptedReusable && _topDynamicRefreshUnchanged < kMaxUnchanged) {
      _topSampleRefreshHeldForVideo = YES;
    }
    _topSampleRefreshArmed = NO;
    ++_topSampleRefresh;
    return;
  }
  _topSampleRefreshHeldForVideo = NO;
  [self armTopSampleRefreshAfter:kBackoff[_topDynamicRefreshUnchanged]];
}

- (void)armTopSampleRefreshAfter:(double)after {
  const NSUInteger refresh = ++_topSampleRefresh;
  _topSampleRefreshArmed = YES;
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(after * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (!s || s->_topSampleRefresh != refresh) {
      return;
    }
    s->_topSampleRefreshArmed = NO;
    if (!s->_closed && s->_active) {
      if (s->_hasPlayingVideo) {
        s->_topSampleRefreshHeldForVideo = YES;
      } else if (s->_ghostVisible) {
        [s requestTopSample:0];
      } else {
        s->_topSampleWanted = YES;
      }
    }
  });
}

namespace {
struct DewSurfaceCopyContext {
  void (^block)(NSData* _Nullable pixels, int width, int height, int surfacePixelWidth);
};

static void DewSurfaceCopyTrampoline(void* rawCtx,
                                    const uint8_t* rgba,
                                    int width,
                                    int height,
                                    int surfacePixelWidth) {
  @autoreleasepool {
    auto* ctx = static_cast<DewSurfaceCopyContext*>(rawCtx);
    void (^block)(NSData* _Nullable, int, int, int) = ctx->block;
    delete ctx;
    NSData* pixelData = nil;
    if (rgba && width > 0 && height > 0) {
      const size_t bytes = static_cast<size_t>(width) * static_cast<size_t>(height) * 4u;
      pixelData = [NSData dataWithBytes:rgba length:bytes];
    }
    if (!block) {
      return;
    }
    if ([NSThread isMainThread]) {
      block(pixelData, width, height, surfacePixelWidth);
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        block(pixelData, width, height, surfacePixelWidth);
      });
    }
  }
}
}  // namespace

- (void)sampleTopColor {
  [self sampleTopColorFromSurface:YES];
}

- (void)sampleTopColorFromSurface:(BOOL)fromSurface {
  if (kNoTopSample) {
    return;
  }
  if (!_cefBrowser || !_active || !_ghostVisible || _closed || _awaitingDocument || ![self topSamplingAllowed] ||
      _hasProtectedVideo) {
    _topSampleWanted = YES;  // still due: taken when the page is shown / back at its top
    return;
  }
  if (_topSampleInFlight) {
    _topSampleWanted = YES;
    return;
  }
  _topSampleInFlight = YES;  // one screenshot at a time per browser
  const NSTimeInterval prevLastTopSampleTime = _lastTopSampleTime;
  ++_topColorSampleCount;
  _lastTopSampleTime = DewUptime();
  const NSUInteger generation = _documentGeneration;
  NSColorSpace* screenSpace = (_hostView.window.screen ?: NSScreen.mainScreen).colorSpace;
  const CGFloat pageHeight = MAX(1, _hostView.bounds.size.height);
  const CGFloat pageWidth = _hostView.bounds.size.width;
  const CGFloat backing = _hostView.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor;
  const double zoom = _zoomLevel;
  const double gutter = _scrollbarGutter * pow(1.2, zoom);  // CSS px → points
  const NSUInteger activity = _activityGeneration;
  const BOOL churning = [self topChurning];
  const NSUInteger inputGeneration = [self scrollInput].generation;
  NSString* signature = _topSignature;
  NSString* topKey = _topKey;
  const BOOL loadingAtStart = _isLoading;
  const BOOL reusable = _topReusable;
  NSURL* pageURL = [self committedMainFrameURL];
  const BOOL wantPicture = !kNoPagePicture &&
      (!_lastPictureData || ![_lastPictureURL isEqual:pageURL] || DewUptime() - _lastPictureAt >= 15.0);
  __weak DewBrowser* weakSelf = self;

  void (^handleDecoded)(BOOL, NSColor*, DewTopEdge*, NSData*, size_t, double, double, double) =
      ^(BOOL decoded, NSColor* c, DewTopEdge* edge, NSData* picture, size_t surfaceWidth, double micros,
        double measureMicros, double pictureMicros) {
        DewBrowser* s2 = weakSelf;
        if (!s2) {
          return;
        }
        s2->_topStripAnalysisMicros += micros;
        s2->_topEdgeMeasureMicros += measureMicros;
        s2->_pagePictureMicros += pictureMicros;
        if (s2->_closed || s2->_documentGeneration != generation) {
          [s2 finishTopColorSample];
          return;  // an old document's
        }
        if (!decoded) {
          [s2 finishTopColorSample];
          [s2 topSampleFailed];  // not painted yet, or unreadable
          return;
        }
        s2->_topSampleFailures = 0;
        // Moved (scrolled, a rubber-band, the top changing, a resize) since the capture began: it may
        // not show the page's settled top. Keep what's shown; measure again once settled.
        if (![s2 topSampleStillValid:activity input:inputGeneration]) {
          ++s2->_topSampleScrollDiscards;
          [s2 finishTopColorSample];
          [s2 requestTopSample:0];
          return;
        }
        void (^completeCapture)(void) = ^{
          DewBrowser* s3 = weakSelf;
          if (!s3) {
            return;
          }
          // The capture stays in flight until this decision (no other one starts).
          [s3 finishTopColorSampleQuietly];
          if (s3->_closed || s3->_documentGeneration != generation) {
            [s3 pumpTopSample];
            return;
          }
          if (![s3 topSampleStillValid:activity input:inputGeneration]) {
            ++s3->_topSampleScrollDiscards;
            [s3 requestTopSample:0];
            return;
          }
          // A same-document navigation meanwhile: the capture's page is unknown.
          NSURL* now = [s3 committedMainFrameURL];
          // A capture amid changes may not show what its signature describes: never
          // reused (and verified once the changes stop).
          const BOOL settledCapture = !churning && ![s3 topChurning] &&
                                      [signature ?: @"" isEqualToString:s3->_topSignature ?: @""];
          [s3 publishTopColor:c
                         edge:edge
                      picture:picture
                    signature:signature
                       topKey:topKey
               loadingAtStart:loadingAtStart
                     reusable:reusable && settledCapture
                      pageURL:[now isEqual:pageURL] ? pageURL : nil
                    pageWidth:pageWidth
                         zoom:zoom
                      backing:backing
                 surfaceWidth:surfaceWidth];
          [s3 pumpTopSample];
        };
        const NSTimeInterval nowAfter = DewUptime();
        const DewScrollInputState postInput = [s2 scrollInput];
        const BOOL recentScroll = (postInput.lastInput > 0 && nowAfter - postInput.lastInput < 2.0) ||
                                  (s2->_lastScrollEventAt > 0 && nowAfter - s2->_lastScrollEventAt < 1.5);
        const double grace =
            (!loadingAtStart && !s2->_isLoading && !recentScroll) ? kTopSampleSettledScrollGrace : kTopSampleScrollGrace;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(grace * NSEC_PER_SEC)), dispatch_get_main_queue(),
                       completeCapture);
      };

  // Patch 0037: copy only the top 4 DIP directly from Viz via RenderWidgetHostView::CopyFromSurface.
  // Eliminates the full-viewport ~21–27 MB GPU readback texture, PNG encode/decode, and base64 CDP round-trip.
  if (fromSurface && !kNoNativeTopCopy && dew::CopySurfaceRegionSupported()) {
    auto* ctx = new DewSurfaceCopyContext{^(NSData* pixels, int w, int h, int surfacePixelWidth) {
      DewBrowser* s = weakSelf;
      if (!s) {
        return;
      }
      if (!pixels || w <= 0 || h <= 0) {
        [s finishTopColorSample];
        if (s->_documentGeneration == generation) {
          [s topSampleFailed];
        }
        return;
      }
      const size_t sw = (size_t)w;
      const size_t sh = (size_t)h;
      const size_t reportedSurfaceW = surfacePixelWidth > 0 ? (size_t)surfacePixelWidth : sw;
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSColor* c = nil;
        DewTopEdge* edge = nil;
        double measureMicros = 0;
        const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        const BOOL decoded = [DewBrowser topStripFromRawRGBA:pixels
                                                      width:sw
                                                     height:sh
                                                  pageWidth:pageWidth
                                                     gutter:gutter
                                                screenSpace:screenSpace
                                                      color:&c
                                                       edge:&edge
                                              measureMicros:&measureMicros];
        const double micros = (CFAbsoluteTimeGetCurrent() - started) * 1e6;
        dispatch_async(dispatch_get_main_queue(), ^{
          handleDecoded(decoded, c, edge, nil, reportedSurfaceW, micros, measureMicros, 0);
        });
      });
    }};
    if (!dew::CopySurfaceRegion(_cefBrowser->GetIdentifier(), 0, 0, 0, 4, 0, 0, 3000, ctx, DewSurfaceCopyTrampoline)) {
      delete ctx;
      // Surface not ready yet (e.g. first post-eviction frame after patch 0036 or initial paint): undo the rate-limit
      // stamp so a short 0.25 s retry catches the first frame without a 1.0 s lockout or premature retry exhaustion.
      _lastTopSampleTime = prevLastTopSampleTime;
      if (_topColorSampleCount > 0) {
        --_topColorSampleCount;
      }
      const NSUInteger maxSurfaceRetries = _isLoading ? 12 : 6;
      if (_documentGeneration == generation && ++_topSampleSurfaceRetries <= maxSurfaceRetries) {
        [self finishTopColorSampleQuietly];
        [self requestTopSample:0.25];
      } else {
        _topSampleSurfaceRetries = 0;
        [self finishTopColorSample];
        if (_documentGeneration == generation) {
          [self topSampleFailed];
        }
      }
      return;
    }
    _topSampleSurfaceRetries = 0;
    return;
  }

  NSString* params = [NSString stringWithFormat:@"{\"format\":\"png\",\"optimizeForSpeed\":true,\"fromSurface\":%@}",
                                                fromSurface ? @"true" : @"false"];
  [self executeDevToolsMethod:@"Page.captureScreenshot"
                   paramsJSON:params
                   completion:^(NSString* json, NSString* error) {
                     DewBrowser* s = weakSelf;
                     if (!s) {
                       return;
                     }
                     if (!json) {
                       [s finishTopColorSample];
                       if (s->_documentGeneration == generation) {
                         [s topSampleFailed];
                       }
                       return;
                     }
                     dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                       NSColor* c = nil;
                       DewTopEdge* edge = nil;
                       double measureMicros = 0;
                       size_t surfaceWidth = 0;
                       NSData* picture = nil;
                       double pictureMicros = 0;
                       const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
                       const BOOL decoded = [DewBrowser topStripFromScreenshotJSON:json
                                                                        pageWidth:pageWidth
                                                                       pageHeight:pageHeight
                                                                           gutter:gutter
                                                                      screenSpace:screenSpace
                                                                      wantPicture:wantPicture
                                                                            color:&c
                                                                             edge:&edge
                                                                     surfaceWidth:&surfaceWidth
                                                                    measureMicros:&measureMicros
                                                                          picture:&picture
                                                                    pictureMicros:&pictureMicros];
                       const double micros = (CFAbsoluteTimeGetCurrent() - started) * 1e6 - pictureMicros;
                       dispatch_async(dispatch_get_main_queue(), ^{
                         handleDecoded(decoded, c, edge, picture, surfaceWidth, micros, measureMicros, pictureMicros);
                       });
                     });
                   }];
}

- (void)pumpThumbnailIfNeeded {
  if (!_thumbnailNeeded || _isLoading || !_topEdgeSampled || _topEdgeProvisional || _awaitingDocument || _closed ||
      !_active || !_ghostVisible || _hasProtectedVideo || kNoPagePicture || kNoNativeTopCopy ||
      !dew::CopySurfaceRegionSupported()) {
    return;
  }
  NSURL* url = [self committedMainFrameURL] ?: _topEdgePageURL;
  if (!url) {
    return;
  }
  const BOOL missingPicture = !_lastPictureData || ![_lastPictureURL isEqual:url];
  const double sinceWidth = DewUptime() - _lastWidthChangeTime;
  if (!missingPicture && _lastWidthChangeTime > 0 && sinceWidth < 1.2) {
    // Avoid triggering a full-page Viz readback + JPEG encode between rapid consecutive window resizes.
    const NSUInteger settle = _topEdgeSettleCount;
    const double wait = MAX(0.05, 1.2 - sinceWidth);
    __weak DewBrowser* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      DewBrowser* s = weakSelf;
      if (s && s->_topEdgeSettleCount == settle) {
        [s pumpThumbnailIfNeeded];
      }
    });
    return;
  }
  [self captureThumbnailIfNeededForURL:url
                            generation:_documentGeneration
                           screenSpace:(_hostView.window.screen ?: NSScreen.mainScreen).colorSpace];
}

// Native crash-card thumbnail (patch 0037): GPU-downscaled directly by Viz to <= 256 px wide so we never read back
// a full-viewport RGBA buffer just to shrink it to a frosted crash-card preview.
- (void)captureThumbnailIfNeededForURL:(NSURL*)pageURL
                            generation:(NSUInteger)generation
                           screenSpace:(NSColorSpace*)screenSpace {
  if (kNoPagePicture || kNoNativeTopCopy || !pageURL || !_cefBrowser || !_active || !_ghostVisible || _closed ||
      _hasProtectedVideo || !dew::CopySurfaceRegionSupported()) {
    return;
  }
  if (_dividerResizeActive ||
      (_hostView.window && ([GhostMovesHeldWindows() containsObject:_hostView.window] || _hostView.window.inLiveResize))) {
    return;
  }
  if (_thumbnailInFlight && _thumbnailInFlightGeneration == generation) {
    return;
  }
  const CGFloat pageWidth = _hostView.bounds.size.width;
  const CGFloat pageHeight = _hostView.bounds.size.height;
  const CGFloat backing = _hostView.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor ?: 1.0;
  if (pageWidth <= 0 || pageHeight <= 0 || backing <= 0) {
    return;
  }
  const double fullW = pageWidth * backing;
  const double fullH = pageHeight * backing;
  const double scale = MIN(1.0, 256.0 / fullW);
  const int pw = (int)MAX(1L, llround(fullW * scale));
  const int ph = (int)MAX(1L, llround(fullH * scale));
  _thumbnailInFlight = YES;
  _thumbnailInFlightGeneration = generation;
  const NSUInteger serial = ++_thumbnailRequestSerial;
  __weak DewBrowser* weakSelf = self;
  auto* ctx = new DewSurfaceCopyContext{^(NSData* pixels, int w, int h, int surfacePixelWidth) {
    (void)surfacePixelWidth;
    DewBrowser* s = weakSelf;
    if (!s) {
      return;
    }
    if (!pixels || w <= 0 || h <= 0 || s->_closed || s->_documentGeneration != generation) {
      if (s->_thumbnailRequestSerial == serial) {
        s->_thumbnailInFlight = NO;
      }
      return;
    }
    const size_t tw = (size_t)w;
    const size_t th = (size_t)h;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
      NSData* jpeg = [DewBrowser jpegPictureFromRGBA:pixels width:tw height:th screenSpace:screenSpace];
      const double pictureMicros = (CFAbsoluteTimeGetCurrent() - started) * 1e6;
      dispatch_async(dispatch_get_main_queue(), ^{
        DewBrowser* s2 = weakSelf;
        if (!s2) {
          return;
        }
        if (s2->_thumbnailRequestSerial == serial) {
          s2->_thumbnailInFlight = NO;
        }
        s2->_pagePictureMicros += pictureMicros;
        if (s2->_closed || s2->_documentGeneration != generation || !jpeg.length) {
          return;
        }
        NSURL* now = [s2 committedMainFrameURL];
        if ([now isEqual:pageURL]) {
          s2->_lastPictureData = jpeg;
          s2->_lastPictureURL = pageURL;
          s2->_lastPictureAt = DewUptime();
          s2->_thumbnailNeeded = NO;
          ++s2->_pagePictureCount;
        }
      });
    });
  }};
  if (!dew::CopySurfaceRegion(_cefBrowser->GetIdentifier(), 0, 0, 0, 0, pw, ph, 3000, ctx, DewSurfaceCopyTrampoline)) {
    delete ctx;
    if (_thumbnailRequestSerial == serial) {
      _thumbnailInFlight = NO;
    }
  }
}

// A capture of the page at its top, as it is now laid out: Magic's sample (from any such capture, as before), and the
// band's measurement only when the capture lines up with the page now (width, zoom, surface).
// A capture failed (no screenshot, or nothing painted yet): keep what's shown and try again, a few times; after that,
// the periodic verification of an accepted measurement tries later still (a dynamic top must not go stale for good).
- (void)topSampleFailed {
  if (++_topSampleFailures <= 3) {
    [self requestTopSample:0.5];
  } else if (_acceptedSignature) {
    _topSampleFailures = 0;
  _topSampleSurfaceRetries = 0;
    [self armTopSampleRefresh];
  }
}

// No movement since a capture began (activity in the page, input in its window) and the page still settled at its top.
- (BOOL)topSampleStillValid:(NSUInteger)activity input:(NSUInteger)inputGeneration {
  return _activityGeneration == activity && [self scrollInput].generation == inputGeneration &&
         [self topSamplingAllowed];
}

- (void)publishTopColor:(NSColor*)c
                   edge:(DewTopEdge*)edge
                picture:(NSData*)picture
              signature:(NSString*)signature
                 topKey:(NSString*)topKey
         loadingAtStart:(BOOL)loadingAtStart
               reusable:(BOOL)reusable
                pageURL:(NSURL*)pageURL
              pageWidth:(CGFloat)pageWidth
                   zoom:(double)zoom
                backing:(CGFloat)backing
           surfaceWidth:(size_t)surfaceWidth {
  BOOL changed = NO;
  // What the backoff counts as a change: as `changed`, but a nil color (a nonuniform strip) again is no change.
  BOOL shownChanged = !(c == _pageTopColor || [c isEqual:_pageTopColor]);
  BOOL accepted = NO;  // the band's measurement taken from this capture (not discarded for its geometry)
  if (![c isEqual:_pageTopColor]) {  // Magic's sample: as before, from any capture (at the page's top)
    _pageTopColor = c;
    changed = YES;
  }
  _lastTopSampleSurfaceWidth = (double)surfaceWidth;
  _lastTopSampleExpectedWidth = pageWidth * backing;
  // The band's measurement only from a capture of the page as it is now laid out: not one resized or zoomed during the
  // capture, nor a surface that hasn't caught up with the view (its columns wouldn't line up with the band). Measure
  // again, a bounded number of times.
  if (fabs(_hostView.bounds.size.width - pageWidth) >= 0.5 || fabs(_zoomLevel - zoom) > 0.0001 ||
      fabs((double)surfaceWidth - pageWidth * backing) > 2 * backing) {
    ++_topSampleGeometryDiscards;
    if (_topSampleGeometryRetries++ < 2) {
      [self scheduleTopColorSample:kTopSampleWidthSettle];
    }
  } else {
    accepted = YES;
    _topSampleGeometryRetries = 0;
    const BOOL widthChanged = _topEdgeWidth > 0 && fabs(_topEdgeWidth - pageWidth) >= 0.5;
    _topEdgeWidth = pageWidth;
    _topEdgeZoom = zoom;
    ++_topEdgeSampleSerial;
    // The accepted baseline: what was under the top edge when this capture began, promoted with its look.
    _acceptedSignature = signature;
    _acceptedTopKey = topKey;
    // Only the window's default background under the bar in a capture begun while the page was loading (it cleared its
    // own and hasn't painted yet): the band keeps its look until a capture begun once loaded (one is requested when
    // loading ends).
    const BOOL provisional = [topKey isEqualToString:@"~"] && loadingAtStart;
    if (provisional != _topEdgeProvisional) {
      _topEdgeProvisional = provisional;
      changed = shownChanged = YES;
    }
    if (provisional && !_isLoading) {
      [self requestTopSample:0.25];  // loading ended while it was taken: replaced by one taken now
    }
    // Painted and accepted (not provisional or discarded): the page's last picture for its crash card.
    if (!provisional && picture) {
      _lastPictureData = picture;
      _lastPictureURL = pageURL;
      _lastPictureAt = pageURL ? DewUptime() : 0;
      _thumbnailNeeded = NO;
      ++_pagePictureCount;
    }
    _acceptedReusable = reusable && signature.length > 0;
    _acceptedAt = DewUptime();
    if (_loadEndRecaptureTimer && _scrollStateKnown && !_topEdgeProvisional && _loadEndAt > 0 && _acceptedAt >= _loadEndAt) {
      dispatch_source_cancel(_loadEndRecaptureTimer);
      _loadEndRecaptureTimer = nil;
    }
    _acceptedBacking = backing;
    _acceptedGutter = _scrollbarGutter;
    _topEdgeSampleTopColor = _pageTopColor;
    _topEdgeSampleThemeColor = _themeColor;
    _topEdgeSampleBackgroundColor = _pageBackgroundDefault ? nil : _pageBackgroundColor;
    // Announced with the next change only: a capture confirming what's shown changes nothing for the app.
    if (!_topEdgeSampled) {
      _topEdgeSampled = YES;
      changed = shownChanged = YES;
    }
    if (edge != _topEdge && ![edge isEqual:_topEdge]) {
      _topEdge = edge;
      changed = shownChanged = YES;
    }
    [self updateHostBackground];
    if (pageURL != _topEdgePageURL && ![pageURL isEqual:_topEdgePageURL]) {
      _topEdgePageURL = pageURL;
      changed = shownChanged = YES;
    }
    const BOOL wantsThumbnail =
        !provisional && !picture && pageURL && !kNoPagePicture && !kNoNativeTopCopy &&
        dew::CopySurfaceRegionSupported() &&
        (!_lastPictureData || ![_lastPictureURL isEqual:pageURL] || widthChanged ||
         (shownChanged && DewUptime() - _lastPictureAt >= 15.0) || DewUptime() - _lastPictureAt >= 60.0);
    if (wantsThumbnail) {
      _thumbnailNeeded = YES;
      if (!_isLoading) {
        [self pumpThumbnailIfNeeded];
      }
    }
    if (_acceptedReusable || shownChanged) {
      _topDynamicRefreshUnchanged = 0;
    } else {
      ++_topDynamicRefreshUnchanged;
    }
    [self armTopSampleRefresh];
  }
  const double interval = dew::NextTopChurnInterval(_topChurnInterval, accepted, shownChanged, [self topChurning]);
  if (interval > MAX(1.0, _topChurnInterval) && ++_topSampleBackoffs == 1) {
    Log("top sample: browser %ld backs off amid a busy top", (long)self.cefIdentifier);  // once a browser
  }
  _topChurnInterval = interval;
  if (changed) {
    [self notify:DewStateFieldColors];
  }
}

// The main frame's committed URL, same-document navigations (pushState) included.
- (NSURL*)committedMainFrameURL {
  CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
  return main ? ToURL(main->GetURL()) : nil;
}

- (void)finishTopColorSample {
  _topSampleInFlight = NO;
  [self pumpTopSample];
}

- (void)finishTopColorSampleQuietly {
  _topSampleInFlight = NO;
}

+ (BOOL)topStripFromRawRGBA:(NSData*)pixels
                      width:(size_t)sw
                     height:(size_t)sh
                  pageWidth:(CGFloat)pageWidth
                     gutter:(double)gutter
                screenSpace:(NSColorSpace*)screenSpace
                      color:(NSColor**)color
                       edge:(DewTopEdge**)edge
              measureMicros:(double*)measureMicros {
  *color = nil;
  *edge = nil;
  *measureMicros = 0;
  if (!pixels || sw == 0 || sh == 0 || pixels.length < sw * sh * 4u) {
    return NO;
  }
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGColorSpaceRef srcSpace =
      (screenSpace.CGColorSpace && CGColorSpaceGetNumberOfComponents(screenSpace.CGColorSpace) == 3)
          ? screenSpace.CGColorSpace
          : srgb;
  CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
  CGImageRef strip = provider
                         ? CGImageCreate(sw, sh, 8, 32, sw * 4, srcSpace,
                                         kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, nullptr,
                                         false, kCGRenderingIntentDefault)
                         : nullptr;
  if (provider) {
    CGDataProviderRelease(provider);
  }
  if (!strip) {
    CGColorSpaceRelease(srgb);
    return NO;
  }
  std::vector<uint8_t> rgba(sw * sh * 4, 0);
  CGContextRef stripCtx = CGBitmapContextCreate(rgba.data(), sw, sh, 8, sw * 4, srgb,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(srgb);
  if (!stripCtx) {
    CGImageRelease(strip);
    return NO;
  }
  CGContextSetBlendMode(stripCtx, kCGBlendModeCopy);
  CGContextDrawImage(stripCtx, CGRectMake(0, 0, (CGFloat)sw, (CGFloat)sh), strip);
  CGContextRelease(stripCtx);
  CGImageRelease(strip);
  for (size_t i = 0; i < sw * sh; ++i) {
    uint8_t* p = rgba.data() + i * 4;
    const uint8_t a = p[3];
    if (a > 0 && a < 255) {
      const uint32_t half = a / 2;
      p[0] = (uint8_t)MIN(255u, ((uint32_t)p[0] * 255u + half) / a);
      p[1] = (uint8_t)MIN(255u, ((uint32_t)p[1] * 255u + half) / a);
      p[2] = (uint8_t)MIN(255u, ((uint32_t)p[2] * 255u + half) / a);
    }
  }
  BOOL painted = NO;
  *color = [DewBrowser dominantColorIn:rgba.data() width:sw height:sh painted:&painted];
  if (painted) {
    const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    const size_t gutterPx = pageWidth > 0 ? (size_t)llround(fabs(gutter) * (double)sw / pageWidth) : 0;
    *edge = DewMeasureTopEdge(rgba.data(), sw, sh, gutter < 0 ? gutterPx : 0, gutter > 0 ? gutterPx : 0,
                             pageWidth > 0 ? (double)sw / pageWidth : 1);
    *measureMicros = (CFAbsoluteTimeGetCurrent() - started) * 1e6;
  }
  return painted;
}

+ (NSData*)jpegPictureFromRGBA:(NSData*)pixels width:(size_t)pw height:(size_t)ph screenSpace:(NSColorSpace*)screenSpace {
  if (!pixels || pw == 0 || ph == 0 || pixels.length < pw * ph * 4u) {
    return nil;
  }
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGColorSpaceRef srcSpace =
      (screenSpace.CGColorSpace && CGColorSpaceGetNumberOfComponents(screenSpace.CGColorSpace) == 3)
          ? screenSpace.CGColorSpace
          : srgb;
  CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
  CGImageRef srcImg = provider
                          ? CGImageCreate(pw, ph, 8, 32, pw * 4, srcSpace,
                                          kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, nullptr,
                                          false, kCGRenderingIntentDefault)
                          : nullptr;
  if (provider) {
    CGDataProviderRelease(provider);
  }
  if (!srcImg) {
    CGColorSpaceRelease(srgb);
    return nil;
  }
  CGContextRef ctx = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, srgb, kCGImageAlphaNoneSkipLast);
  CGColorSpaceRelease(srgb);
  NSMutableData* data = nil;
  if (ctx) {
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph));
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), srcImg);
    if (CGImageRef small = CGBitmapContextCreateImage(ctx)) {
      data = [NSMutableData data];
      CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, nullptr);
      if (dest) {
        NSDictionary* options = @{(__bridge NSString*)kCGImageDestinationLossyCompressionQuality : @0.6};
        CGImageDestinationAddImage(dest, small, (__bridge CFDictionaryRef)options);
        if (!CGImageDestinationFinalize(dest)) {
          data = nil;
        }
        CFRelease(dest);
      } else {
        data = nil;
      }
      CGImageRelease(small);
    }
    CGContextRelease(ctx);
  }
  CGImageRelease(srcImg);
  return data.length ? data : nil;
}

// Background queue: decodes a full-surface CDP screenshot, returns the dominant color of its top 4 CSS pixels and the same
// strip measured column by column for the toolbar band (`DewMeasureTopEdge`). Returns NO for failed or unpainted
// captures. YES + nil color is a painted, nonuniform strip: clear the old sample.
+ (BOOL)topStripFromScreenshotJSON:(NSString*)json
                         pageWidth:(CGFloat)pageWidth
                        pageHeight:(CGFloat)pageHeight
                            gutter:(double)gutter  // points
                       screenSpace:(NSColorSpace*)screenSpace
                       wantPicture:(BOOL)wantPicture
                             color:(NSColor**)color
                              edge:(DewTopEdge**)edge
                      surfaceWidth:(size_t*)surfaceWidth
                     measureMicros:(double*)measureMicros
                           picture:(NSData**)picture
                     pictureMicros:(double*)pictureMicros {
  *color = nil;
  *edge = nil;
  *surfaceWidth = 0;
  *measureMicros = 0;
  *picture = nil;
  *pictureMicros = 0;
  NSDictionary* d = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  NSData* png = [[NSData alloc] initWithBase64EncodedString:d[@"data"] ?: @"" options:0];
  if (!png.length) {
    return NO;
  }
  CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)png, nullptr);
  CGImageRef full = src ? CGImageSourceCreateImageAtIndex(src, 0, nullptr) : nullptr;
  if (src) {
    CFRelease(src);
  }
  if (!full) {
    return NO;
  }
  const size_t w = CGImageGetWidth(full), h = CGImageGetHeight(full);
  *surfaceWidth = w;
  const size_t rows = MAX((size_t)2, (size_t)ceil(4.0 * (double)h / pageHeight));  // 4 CSS px at the surface's scale
  CGImageRef strip = CGImageCreateWithImageInRect(full, CGRectMake(0, 0, w, MIN(rows, h)));
  if (wantPicture) {
    const CFAbsoluteTime pictureStarted = CFAbsoluteTimeGetCurrent();
    *picture = [DewBrowser pagePictureFrom:full screenSpace:screenSpace];
    *pictureMicros = (CFAbsoluteTimeGetCurrent() - pictureStarted) * 1e6;
  }
  CGImageRelease(full);
  if (!strip) {
    return NO;
  }
  const size_t sw = CGImageGetWidth(strip), sh = CGImageGetHeight(strip);
  if (sw == 0 || sh == 0) {
    CGImageRelease(strip);
    return NO;
  }
  // CDP surface screenshots hold the display's color space (Display P3 here) but the PNG is untagged: tag it with the
  // screen's space and draw directly into an sRGB RGBA buffer (avoids NSBitmapImageRep + per-pixel ObjC getPixel: calls).
  CGImageRef taggedStrip = nullptr;
  CGImageRef stripSource = strip;
  if (screenSpace.CGColorSpace && CGColorSpaceGetNumberOfComponents(screenSpace.CGColorSpace) == 3) {
    taggedStrip = CGImageCreateCopyWithColorSpace(strip, screenSpace.CGColorSpace);
    if (taggedStrip) {
      stripSource = taggedStrip;
    }
  }
  std::vector<uint8_t> rgba(sw * sh * 4, 0);
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef stripCtx = CGBitmapContextCreate(rgba.data(), sw, sh, 8, sw * 4, srgb,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(srgb);
  if (!stripCtx) {
    if (taggedStrip) {
      CGImageRelease(taggedStrip);
    }
    CGImageRelease(strip);
    return NO;
  }
  CGContextSetBlendMode(stripCtx, kCGBlendModeCopy);
  CGContextDrawImage(stripCtx, CGRectMake(0, 0, (CGFloat)sw, (CGFloat)sh), stripSource);
  CGContextRelease(stripCtx);
  if (taggedStrip) {
    CGImageRelease(taggedStrip);
  }
  CGImageRelease(strip);
  for (size_t i = 0; i < sw * sh; ++i) {
    uint8_t* p = rgba.data() + i * 4;
    const uint8_t a = p[3];
    if (a > 0 && a < 255) {
      const uint32_t half = a / 2;
      p[0] = (uint8_t)MIN(255u, ((uint32_t)p[0] * 255u + half) / a);
      p[1] = (uint8_t)MIN(255u, ((uint32_t)p[1] * 255u + half) / a);
      p[2] = (uint8_t)MIN(255u, ((uint32_t)p[2] * 255u + half) / a);
    }
  }
  BOOL painted = NO;
  *color = [DewBrowser dominantColorIn:rgba.data() width:sw height:sh painted:&painted];
  if (painted) {
    const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    const size_t gutterPx = pageWidth > 0 ? (size_t)llround(fabs(gutter) * (double)sw / pageWidth) : 0;
    *edge = DewMeasureTopEdge(rgba.data(), sw, sh, gutter < 0 ? gutterPx : 0, gutter > 0 ? gutterPx : 0,
                             pageWidth > 0 ? (double)sw / pageWidth : 1);
    *measureMicros = (CFAbsoluteTimeGetCurrent() - started) * 1e6;
  }
  return painted;
}

// The page's last picture from a capture: 256 px wide at most, a JPEG of a few kB. It's only ever shown behind frost (a
// crashed page's card), where finer detail can't be seen; kept compressed so a page costs next to no memory for it.
// The capture is untagged in the screen's space (as in `topStripFromScreenshotJSON:…`): tagged so, drawn into sRGB.
+ (NSData*)pagePictureFrom:(CGImageRef)full screenSpace:(NSColorSpace*)screenSpace {
  const size_t w = CGImageGetWidth(full), h = CGImageGetHeight(full);
  if (w == 0 || h == 0) {
    return nil;
  }
  const double scale = MIN(1.0, 256.0 / (double)w);
  const size_t pw = MAX((size_t)1, (size_t)llround((double)w * scale)), ph = MAX((size_t)1, (size_t)llround((double)h * scale));
  CGImageRef source = full;
  CGImageRef tagged = nullptr;
  if (screenSpace.CGColorSpace && CGColorSpaceGetNumberOfComponents(screenSpace.CGColorSpace) == 3) {
    tagged = CGImageCreateCopyWithColorSpace(full, screenSpace.CGColorSpace);
    if (tagged) {
      source = tagged;
    }
  }
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, srgb, kCGImageAlphaNoneSkipLast);
  CGColorSpaceRelease(srgb);
  NSMutableData* data = nil;
  if (ctx) {
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), source);
    if (CGImageRef small = CGBitmapContextCreateImage(ctx)) {
      data = [NSMutableData data];
      CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, nullptr);
      if (dest) {
        NSDictionary* options = @{(__bridge NSString*)kCGImageDestinationLossyCompressionQuality : @0.6};
        CGImageDestinationAddImage(dest, small, (__bridge CFDictionaryRef)options);
        if (!CGImageDestinationFinalize(dest)) {
          data = nil;
        }
        CFRelease(dest);
      } else {
        data = nil;
      }
      CGImageRelease(small);
    }
    CGContextRelease(ctx);
  }
  if (tagged) {
    CGImageRelease(tagged);
  }
  return data.length ? data : nil;
}

// Renderers Dew ended for a stuck page (pid → when): every page in one hears `ended-stuck`, not a crash. Kept a
// minute (the termination is reported within moments).
static NSMutableDictionary<NSNumber*, NSNumber*>* EndedOnPurpose() {
  static NSMutableDictionary<NSNumber*, NSNumber*>* ended = [NSMutableDictionary dictionary];
  return ended;
}

static void DewNoteRendererEndedOnPurpose(int pid) {
  NSMutableDictionary<NSNumber*, NSNumber*>* ended = EndedOnPurpose();
  const NSTimeInterval now = DewUptime();
  for (NSNumber* key in ended.allKeys) {
    if (now - ended[key].doubleValue > 60) {
      [ended removeObjectForKey:key];
    }
  }
  ended[@(pid)] = @(now);
}

static void DewForgetRendererEndedOnPurpose(int pid) {
  [EndedOnPurpose() removeObjectForKey:@(pid)];
}

static BOOL DewRendererEndedOnPurpose(int pid) {
  NSNumber* at = EndedOnPurpose()[@(pid)];
  return at && DewUptime() - at.doubleValue <= 60;
}

static BOOL DewRendererEndedRecently(NSTimeInterval seconds) {
  const NSTimeInterval now = DewUptime();
  for (NSNumber* at in EndedOnPurpose().allValues) {
    if (now - at.doubleValue <= seconds) {
      return YES;
    }
  }
  return NO;
}

void DewNotePersonInput(NSEvent* event) {
  NSView* content = event.window.contentView;
  if (!content) {
    return;
  }
  // A page in one of Dew's marked layers over the content view (HitOverContentView) is what the click reached, not the
  // page under it; anywhere else the content view answers, as before (AppKit's title bar never takes the credit).
  NSView* hit = HitOverContentView(event.window, event.locationInWindow)
      ?: [content hitTest:[content.superview convertPoint:event.locationInWindow fromView:nil]];
  for (NSView* v = hit; v; v = v.superview) {
    if ([v isKindOfClass:DewHostView.class]) {
      [((DewHostView*)v).owner notePersonInput];
      return;
    }
  }
}

// The person focused an editable field in this page, or types in one: the extensions with content scripts in it hold
// their priority lease (patch 0016), so a password manager's worker answers its field at once on a busy Mac. While
// typing, at most once a second (a lease lasts at least as long). A focus without a click or key in the last 5 s (as a
// page's transient activation) leases once a document (a field autofocused at load): a page's script moving focus
// around doesn't keep extensions boosted.
- (void)leaseExtensionsTyping:(BOOL)typing {
  const auto lease = dew::ExtensionLease().lease;
  if (!lease || !_cefBrowser || _closed) {
    return;
  }
  const NSTimeInterval now = DewUptime();
  if (typing && now - _extensionLeaseTypedAt < 1.0) {
    return;
  }
  if (!typing && now - _personInputAt > 5.0) {
    if (_scriptedFocusLeaseDocument == _documentGeneration + 1) {
      return;
    }
    _scriptedFocusLeaseDocument = _documentGeneration + 1;
  }
  _extensionLeaseTypedAt = now;
  lease(_cefBrowser->GetIdentifier());
}

- (NSData*)lastPictureData {
  return _lastPictureData;
}

- (NSURL*)lastPictureURL {
  return _lastPictureURL;
}

// MARK: Not responding

static const NSTimeInterval kUnresponsiveDelay = 15;  // Chromium's hang delay (kHungRendererDelay)

// A person clicked the shown page or pressed a key for it (mouse and key, down and up, after the page was sent it): its
// main frame is asked to answer, unless a question is already out (one at a time, as for Chromium's hang monitor).
// Asked a moment later, so the question queues behind the input: a click whose own handler sticks (`click` runs on
// mouse-up) is answered only once that handler ends.
- (void)notePersonInput {
  _personInputAt = DewUptime();
  if (_closed || !_cefBrowser || _isCrashed || _discarded || !_active || !_ghostVisible || _pendingJSDialog) {
    return;
  }
  if (_pingID) {
    // The answer to the question out may already be on its way, from before this input reached the page: asked again
    // once it's back, so the newest input is always watched (`pingAnswered:`).
    _inputSincePing = YES;
    return;
  }
  if (_pingScheduled) {
    return;  // the question goes out after this input anyway
  }
  _pingScheduled = YES;
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (s) {
      s->_pingScheduled = NO;
      [s askPageToAnswer];
    }
  });
}

- (void)testAskPageToAnswer {
  [self askPageToAnswer];
}

- (void)askPageToAnswer {
  if (_pingID || _closed || !_cefBrowser || _isCrashed || _discarded || !_active || !_ghostVisible || _pendingJSDialog) {
    return;
  }
  CefRefPtr<CefFrame> main = _cefBrowser->GetMainFrame();
  if (!main || !main->IsValid()) {
    return;
  }
  static int nextPing = 0;
  _pingID = ++nextPing;
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_PING);
  msg->GetArgumentList()->SetInt(0, _pingID);
  main->SendProcessMessage(PID_RENDERER, msg);
  [self armPingDeadline];
}

- (void)armPingDeadline {
  const NSUInteger deadline = ++_pingDeadline;
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kUnresponsiveDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (s && s->_pingDeadline == deadline && s->_pingID) {
      [s pingUnanswered];
    }
  });
}

// No answer in time. Not when Dew itself has the page waiting (a JS dialog, a modal window or a sheet over its
// window: the renderer can be waiting for those, e.g. a print dialog), or while its DevTools window is open (it may be
// paused in the debugger): then the question is called off.
- (void)pingUnanswered {
  if (!_active) {
    return;  // hidden: watched again once shown (-setVisible:)
  }
  if (!_ghostVisible) {
    [self armPingDeadline];  // its window is out of sight (minimized): looked at again later
    return;
  }
  NSWindow* window = _hostView.window;
  if (_closed || _isCrashed || [self rendererWaitsForADialog] || NSApp.modalWindow || window.attachedSheet ||
      (_cefBrowser && _cefBrowser->GetHost()->HasDevTools())) {
    [self callOffPing];
    return;
  }
  [self reportUnresponsive];
}

// A JS dialog keeps its renderer waiting for the person: this page's, or another page's in the same renderer (one main
// thread for all of them, e.g. a page and the one it opened). Not knowing either pid, another page's dialog counts too:
// better no card than a false one.
- (BOOL)rendererWaitsForADialog {
  if (_pendingJSDialog) {
    return YES;
  }
  const int pid = [self currentMainRendererPID];
  for (DewBrowser* b in LiveBrowsers()) {
    if (b == self || !b->_pendingJSDialog) {
      continue;
    }
    const int other = [b currentMainRendererPID];
    if (!pid || !other || other == pid) {
      return YES;
    }
  }
  return NO;
}

// Says the page is stuck, unless a report is already waiting for the app's answer (both watches can report).
- (void)reportUnresponsive {
  if (_awaitingHangAnswer || _closed) {
    return;
  }
  _awaitingHangAnswer = YES;
  _toldUnresponsive = YES;
  ++_unresponsiveReports;
  Log("browser %ld: not responding (report %lu)", (long)_handleIdentifier, (unsigned long)_unresponsiveReports);
  __weak DewBrowser* weakSelf = self;
  DewUnresponsiveRequest* request = [[DewUnresponsiveRequest alloc]
      initWithWait:^{
        [weakSelf keepWaitingForStuckPage];
      }
      terminate:^{
        [weakSelf endStuckRenderer];
      }];
  [self.delegate browser:self becameUnresponsive:request];
}

// Wait: still unanswered after another kUnresponsiveDelay, it's reported again.
- (void)keepWaitingForStuckPage {
  _awaitingHangAnswer = NO;
  if (_cefHangCallback) {
    CefRefPtr<CefUnresponsiveProcessCallback> callback = _cefHangCallback;
    _cefHangCallback = nullptr;
    callback->Wait();
  }
  if (_pingID && !_closed) {
    [self armPingDeadline];
  }
}

// Reload: the stuck renderer is ended (`renderProcessTerminated` follows; pages sharing it go with it): through
// Chromium's own callback when it reported, else by its pid (only a child process of this app). Unknown: nothing
// ends, and the app recreates the page.
- (void)endStuckRenderer {
  _awaitingHangAnswer = NO;
  // The renderer of the main frame there is now, never one a navigation left behind.
  const int pid = [self currentMainRendererPID];
  if (_cefHangCallback) {
    CefRefPtr<CefUnresponsiveProcessCallback> callback = _cefHangCallback;
    _cefHangCallback = nullptr;
    if (pid) {
      DewNoteRendererEndedOnPurpose(pid);
    }
    callback->Terminate();
    return;
  }
  struct proc_bsdinfo info = {};
  if (pid <= 1 || pid == getpid() ||
      proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info) || (int)info.pbi_ppid != getpid()) {
    Log("browser %ld: stuck renderer unknown (pid %d): not ended", (long)_handleIdentifier, pid);
    return;
  }
  Log("browser %ld: ending its stuck renderer (pid %d)", (long)_handleIdentifier, pid);
  DewNoteRendererEndedOnPurpose(pid);
  kill(pid, SIGKILL);
}

// Task Manager's End process: a renderer ended by its pid, only a child process of this app and only the one the list
// saw (its start time: a pid used again since is another process), noted first so every page in it hears `ended-stuck`
// (not a crash), as for a stuck page's Reload. A kill that fails takes the note back.
+ (BOOL)endRendererProcess:(int)pid startTime:(uint64_t)startTime {
  struct proc_bsdinfo info = {};
  if (pid <= 1 || pid == getpid() ||
      proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info) || (int)info.pbi_ppid != getpid()) {
    Log("task manager: process %d isn't one of Dew's: not ended", pid);
    return NO;
  }
  struct rusage_info_v4 usage = {};
  if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t*)&usage) != 0 || usage.ri_proc_start_abstime != startTime) {
    Log("task manager: process %d isn't the one listed: not ended", pid);
    return NO;
  }
  Log("task manager: ending renderer process %d", pid);
  DewNoteRendererEndedOnPurpose(pid);
  if (kill(pid, SIGKILL) == 0) {
    return YES;
  }
  DewForgetRendererEndedOnPurpose(pid);
  return NO;
}

- (int)mainRendererProcessID {
  return [self currentMainRendererPID];
}

// The main frame's renderer pid, tied to that frame: a navigation into another renderer replaces the main frame (a
// new identifier), and a pid learned from the old one no longer counts.
- (void)learnMainRendererPID:(int)pid frame:(CefRefPtr<CefFrame>)frame {
  if (pid > 1 && frame) {
    _mainRendererPID = pid;
    _mainRendererFrame = frame->GetIdentifier().ToString();
  }
}

// The main frame's renderer pid when no answer has told it yet (a page another page opened can commit and load before
// this browser hears of it): asked at a main-frame load end and when the page is shown. The answer is a ping's, with an
// id no question has (-1).
- (void)askMainRendererPIDIfUnknown {
  if (_closed || !_cefBrowser || _isCrashed || _discarded || [self currentMainRendererPID]) {
    return;
  }
  CefRefPtr<CefFrame> main = _cefBrowser->GetMainFrame();
  if (!main || !main->IsValid()) {
    return;
  }
  CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(DEW_MSG_PING);
  msg->GetArgumentList()->SetInt(0, -1);
  main->SendProcessMessage(PID_RENDERER, msg);
}

- (int)currentMainRendererPID {
  CefRefPtr<CefFrame> main = _cefBrowser ? _cefBrowser->GetMainFrame() : nullptr;
  if (_mainRendererPID <= 1 || !main || main->GetIdentifier().ToString() != _mainRendererFrame) {
    return 0;
  }
  return _mainRendererPID;
}

- (void)pingAnswered:(int)ping {
  if (ping != _pingID) {
    return;
  }
  const BOOL followUp = _inputSincePing;
  [self callOffPing];
  if (followUp) {
    // Input since then: asked again the way input is (a moment later: input and questions take separate ways to the
    // page, so the question must not overtake it).
    [self notePersonInput];
  }
}

// The question is answered, or no answer is coming (hidden, another document, a dialog): a page reported stuck isn't
// any more.
- (void)callOffPing {
  _pingID = 0;
  _inputSincePing = NO;
  ++_pingDeadline;
  _awaitingHangAnswer = NO;
  _cefHangCallback = nullptr;
  if (_toldUnresponsive) {
    _toldUnresponsive = NO;
    if (!_closed) {
      [self.delegate browserBecameResponsive:self];
    }
  }
}

// Chromium's hang monitor, when it reports (a page without a DevTools session): the same report, and its callback
// ends the renderer on Reload.
- (void)onRenderProcessUnresponsive:(CefRefPtr<CefUnresponsiveProcessCallback>)callback {
  if (_closed) {
    return;  // nobody to ask: it keeps waiting
  }
  _cefHangCallback = callback;
  [self reportUnresponsive];
}

- (void)onRenderProcessResponsive {
  if (!_active) {
    _cefHangCallback = nullptr;  // Chromium stops watching a hidden page and says so: not an answer
    return;
  }
  [self callOffPing];
}

// The Magic theme's sampled top (unchanged algorithm): the color of a 6-wide RGB bin holding ≥60% of the strip.
+ (NSColor*)dominantColorIn:(const uint8_t*)rgba width:(size_t)width height:(size_t)height painted:(BOOL*)painted {
  *painted = NO;
  std::map<uint32_t, int> hist;
  int total = 0;
  int opaque = 0;
  uint32_t lastKey = UINT32_MAX;
  int lastRun = 0;
  for (size_t i = 0; i < width * height; ++i) {
    const uint8_t* p = rgba + i * 4;
    if (p[3] < 128) {
      total++;  // not painted yet: counts against dominance, never as a color
      continue;
    }
    // Quantise to 5-level tolerance like WebKit's "max difference 5".
    const uint32_t key = ((uint32_t)(p[0] / 6) << 16) | ((uint32_t)(p[1] / 6) << 8) | (uint32_t)(p[2] / 6);
    if (key == lastKey) {
      ++lastRun;
    } else {
      if (lastRun > 0) {
        hist[lastKey] += lastRun;
      }
      lastKey = key;
      lastRun = 1;
    }
    opaque++;
    total++;
  }
  if (lastRun > 0) {
    hist[lastKey] += lastRun;
  }
  *painted = total > 0 && opaque >= total * 0.9;
  if (!*painted) {
    return nil;
  }
  uint32_t best = 0;
  int bestCount = 0;
  for (auto& it : hist) {
    if (it.second > bestCount) {
      bestCount = it.second;
      best = it.first;
    }
  }
  if (total == 0 || bestCount < total * 0.6) {
    return nil;
  }
  double r = ((best >> 16) & 0xff) * 6 + 3, g = ((best >> 8) & 0xff) * 6 + 3, b = (best & 0xff) * 6 + 3;
  return [NSColor colorWithSRGBRed:MIN(r, 255) / 255.0 green:MIN(g, 255) / 255.0 blue:MIN(b, 255) / 255.0 alpha:1];
}

// MARK: Popups

- (DewOpenDecision)onBeforePopupURL:(NSURL*)url
                       disposition:(DewDisposition)disposition
                          features:(DewPopupFeatures*)features
                       userGesture:(BOOL)gesture
                           popupId:(int)popupId
                            client:(CefRefPtr<CefClient>&)client
                         extraInfo:(CefRefPtr<CefDictionaryValue>&)extraInfo {
  id<DewBrowserDelegate> delegate = self.delegate;
  DewOpenDecision decision = delegate ? [delegate browser:self willOpenURL:url disposition:disposition features:features userGesture:gesture]
                                     : DewOpenDecisionBlock;
  if (decision != DewOpenDecisionAllow) {
    return decision;
  }
  DewEngineCore* engine = _engine;
  DewBrowser* child = [[DewBrowser alloc] initWithEngine:engine
                                           profileKind:_profileKind
                                             profileID:_profileIdentifier
                                        requestContext:_requestContext
                                                active:YES
                                              internal:_internal];
  child.opener = self;
  child->_url = url;
  // Patch 0054's login pop-up rule: only a pop-up window (opened with a window's features) a click opened, from a page
  // of a site. A tab, a window or a Peek a click opened (target=_blank, ⌘-click) is a page of its own: never armed here
  // (Dew's sign-in pop-up arms its own: -watchAsLoginPopupOpenedFrom:).
  if (gesture && disposition == DewDispositionNewPopup) {
    [child watchAsLoginPopupOpenedFrom:self.url];
  }
  [engine registerBrowser:child];
  client = child.client;
  extraInfo = [engine makeExtraInfo];
  if (extraInfo) {
    child.scriptsVersionAtCreate = engine.scriptsVersion;
    child.drmWatchVersionAtCreate = engine.drmWatchVersion;
  }
  if (disposition == DewDispositionNewPopup) {
    // Patch 0064 tells extensions Dew's pages are normal windows; a pop-up window (a window's features) stays a popup,
    // as in Chrome.
    if (!extraInfo) {
      extraInfo = CefDictionaryValue::Create();
    }
    extraInfo->SetString("dew_window_type", "popup");
  }
  _pendingPopups[popupId] = PendingPopup{child, disposition, features};
  return DewOpenDecisionAllow;
}

- (void)onStorageAccessRefusedForSite:(NSString*)site onSite:(NSString*)topLevelSite reason:(NSInteger)reason {
  id<DewBrowserDelegate> d = self.delegate;
  if (!self.isClosed && [d respondsToSelector:@selector(browser:storageAccessRefusedForSite:onSite:reason:)]) {
    [d browser:self storageAccessRefusedForSite:site onSite:topLevelSite reason:reason];
  }
}

// `url` is on `site` ("https://fancode.com", a schemeful site): the same scheme, and its host or a subdomain of it.
static BOOL DewURLIsOnSite(NSURL* url, NSString* site) {
  NSURL* s = [NSURL URLWithString:site];
  NSString* host = url.host.lowercaseString;
  NSString* siteHost = s.host.lowercaseString;
  return host.length && siteHost.length && [url.scheme.lowercaseString isEqualToString:s.scheme.lowercaseString] &&
         ([host isEqualToString:siteHost] || [host hasSuffix:[@"." stringByAppendingString:siteHost]]);
}

- (void)onLoginPopupGrantedSite:(NSString*)site onSite:(NSString*)topLevelSite {
  if ([_loginPopupPriorGrants containsObject:site]) {
    return;  // there before this pop-up (now extended): never this pop-up's to take back
  }
  if (!_loginPopupFreshGrants) {
    _loginPopupFreshGrants = [NSMutableDictionary dictionary];
  }
  _loginPopupFreshGrants[site] = topLevelSite;
}

/// The pop-up closed. A sign-in pop-up closes itself (window.close(), or its opener's popup.close()) or goes back to the
/// opener's site (an OAuth callback); an ad or "subscribe" pop-up is closed by the person or by Dew. Then the grants
/// this pop-up created are taken back; ones it only extended stay.
- (void)endLoginPopupGrants {
  NSDictionary<NSString*, NSString*>* fresh = [_loginPopupFreshGrants copy];
  _loginPopupFreshGrants = nil;
  if (!fresh.count || !_closeRequestedByApp || _loginPopupReturned) {
    return;
  }
  for (NSString* site in fresh) {
    NSURL* topLevel = [NSURL URLWithString:fresh[site]];
    if (topLevel) {
      BOOL removed = [_engine revokeStorageAccessForSite:site onSite:topLevel profile:_profileKind profileID:_profileIdentifier];
      dew::Log("login pop-up closed by the app before it finished: its storage-access grant %s", removed ? "removed" : "not removed");
    }
  }
}

- (void)onStorageAccessGrantedToSite:(NSString*)site onSite:(NSString*)topLevelSite {
  id<DewBrowserDelegate> d = self.delegate;
  if (!self.isClosed && [d respondsToSelector:@selector(browser:storageAccessGrantedToSite:onSite:)]) {
    [d browser:self storageAccessGrantedToSite:site onSite:topLevelSite];
  }
}

- (void)onBeforePopupAborted:(int)popupId {
  auto it = _pendingPopups.find(popupId);
  if (it == _pendingPopups.end()) {
    return;
  }
  DewBrowser* child = it->second.child;
  _pendingPopups.erase(it);
  [_engine unregisterBrowser:child];
}

- (BOOL)onPopupBrowserViewCreated:(CefRefPtr<CefBrowserView>)popupView isDevTools:(BOOL)devtools {
  return NO;
}

- (CefRefPtr<CefBrowserViewDelegate>)delegateForPopupWithClient:(CefRefPtr<CefClient>)client isDevTools:(BOOL)devtools {
  return nullptr;
}

- (BOOL)onOpenURLFromTab:(NSURL*)url disposition:(DewDisposition)disposition userGesture:(BOOL)gesture {
  DewPopupFeatures* features = [DewPopupFeatures new];
  id<DewBrowserDelegate> delegate = self.delegate;
  DewOpenDecision decision = delegate ? [delegate browser:self willOpenURL:url disposition:disposition features:features userGesture:gesture]
                                     : DewOpenDecisionBlock;
  if (decision != DewOpenDecisionAllow || !url) {
    return YES;
  }
  // Opened by its address, so it has no `window.opener`: the app may open it as a page of its own (in the engine its
  // address routes to) rather than as this page's child.
  if ([delegate browser:self opensURLInNewPage:url disposition:disposition]) {
    return YES;
  }
  DewEngineCore* engine = _engine;
  DewBrowser* child = [[DewBrowser alloc] initWithEngine:engine
                                           profileKind:_profileKind
                                             profileID:_profileIdentifier
                                        requestContext:_requestContext
                                                active:disposition != DewDispositionNewBackgroundTab
                                              internal:_internal];
  child.opener = self;
  if (_hostView.bounds.size.width >= 50 && _hostView.bounds.size.height >= 50) {
    [child setInitialSize:_hostView.bounds.size];
  }
  [engine registerBrowser:child];
  CefRefPtr<CefDictionaryValue> childExtra = [engine makeExtraInfo];
  if (childExtra) {
    child.scriptsVersionAtCreate = engine.scriptsVersion;
    child.drmWatchVersionAtCreate = engine.drmWatchVersion;
  }
  if (disposition == DewDispositionNewPopup) {
    // Patch 0064: a pop-up window stays a popup to extensions, as from -onBeforePopupURL:.
    if (!childExtra) {
      childExtra = CefDictionaryValue::Create();
    }
    childExtra->SetString("dew_window_type", "popup");
  }
  [child createWithURL:url extraInfo:childExtra];
  __weak DewBrowser* weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (s && !child.isClosed) {
      [s.delegate browser:s didOpenChild:child disposition:disposition features:features];
    }
  });
  return YES;
}

// MARK: Keyboard, dialogs, permissions, menus

- (BOOL)onKeyEvent:(NSEvent*)event pre:(BOOL)pre {
  // A key sent through DevTools (`dew key`) is for this page alone, but Chromium builds it an NSEvent with no window, and
  // it would run the app's shortcuts for whichever page has the keyboard (⌘W closing that page) whenever the app is
  // active. Before the page: it goes on to the page. After: taken, or Chromium would offer it to the main menu.
  if (event.window == nil && event.windowNumber == 0) {
    return !pre;
  }
  id<DewBrowserDelegate> d = self.delegate;
  return d ? [d browser:self handleKeyEvent:event preDispatch:pre] : NO;
}

- (BOOL)onChromeCommand:(int)commandId {
  // Chrome accelerators/menu commands never run on their own: Dew owns every shortcut.
  return NO;
}

- (BOOL)onJSDialog:(DewJSDialogRequest*)request {
  id<DewBrowserDelegate> d = self.delegate;
  if (!d) {
    return NO;
  }
  BOOL handled = [d browser:self requestsJSDialog:request];
  if (handled) {
    _pendingJSDialog = request;
    [self callOffPing];  // the page waits for the person now, not stuck
  }
  return handled;
}

- (void)cancelPendingJSDialog {
  DewJSDialogRequest* request = _pendingJSDialog;
  _pendingJSDialog = nil;
  [request dismissFromEngine];
}

- (void)onPermissionRequest:(DewPermissionRequest*)request {
  // Kept first, so Chrome closing it reaches it (`onDismissPermissionPrompt`) even on Dew's own no below.
  [_pendingPermissions addObject:request];
  if (_pendingPermissions.count > 20) {
    [_pendingPermissions removeObjectAtIndex:0];
  }
  id<DewBrowserDelegate> d = self.delegate;
  if (!d) {
    [request dismissUnseen];
    return;
  }
  [d browser:self requestsPermission:request];
}

- (void)onDismissPermissionPrompt:(uint64_t)promptId {
  for (DewPermissionRequest* r in [_pendingPermissions copy]) {
    if (!r.isMediaRequest && r.promptId == promptId) {
      [r dismissFromEngine];
      [_pendingPermissions removeObject:r];
    }
  }
}

- (NSArray<DewContextMenuAction*>*)contextActionsFor:(DewContextMenuContext*)context {
  id<DewBrowserDelegate> d = self.delegate;
  return d ? [d browser:self contextMenuActionsForContext:context] : @[];
}

- (void)contextActionSelected:(NSString*)identifier context:(DewContextMenuContext*)context {
  [self.delegate browser:self didSelectContextMenuAction:identifier context:context];
}

// MARK: DevTools protocol (per page)

static BOOL IsStatelessDevToolsMethod(NSString* method) {
  return [method isEqualToString:@"Page.captureScreenshot"] ||
         [method isEqualToString:@"Page.getNavigationHistory"] ||
         [method isEqualToString:@"Page.navigateToHistoryEntry"] ||
         [method isEqualToString:@"Runtime.evaluate"] ||
         [method isEqualToString:@"Storage.clearDataForOrigin"];
}

- (void)scheduleDevToolsDetachIfIdle {
  static const bool kKeepDevTools = getenv("DEW_ENGINE_KEEP_DEVTOOLS") != nullptr;
  if (kKeepDevTools || _closed || _devToolsPersistent || _devToolsEventHandler || !_devToolsRegistration ||
      !_devToolsCallbacks.empty() || !_routedSessions->Empty()) {
    return;
  }
  const NSUInteger gen = ++_devToolsDetachGen;
  __weak DewBrowser* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    DewBrowser* s = weakSelf;
    if (!s || s->_closed || s->_devToolsDetachGen != gen || s->_devToolsPersistent || s->_devToolsEventHandler ||
        !s->_devToolsCallbacks.empty() || !s->_routedSessions->Empty()) {
      return;
    }
    s->_devToolsRegistration = nullptr;
  });
}

- (void)registerDevToolsObserver {
  ++_devToolsDetachGen;
  if (_devToolsRegistration || !_cefBrowser) {
    return;
  }
  class Observer : public CefDevToolsMessageObserver {
   public:
    Observer(DewBrowser* b, std::shared_ptr<RoutedDevToolsSessions> routes) : browser_(b), routes_(std::move(routes)) {}
    // Messages on sessions Dew attached for a client outside Dew go to that client alone, in order, whole.
    bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser, const void* message, size_t message_size) override {
      if (routes_->Empty()) {
        return false;
      }
      const char* bytes = static_cast<const char*>(message);
      std::string session = TopLevelSessionID(bytes, message_size);
      if (session.empty()) {
        return false;
      }
      std::string root = routes_->RootFor(session);
      if (root.empty()) {
        return false;
      }
      NSData* data = [NSData dataWithBytes:message length:message_size];
      // The sessions it attaches are routed from their first message on, which follows this one.
      static const char kAttached[] = "\"Target.attachedToTarget\"";
      static const char kDetached[] = "\"Target.detachedFromTarget\"";
      const bool attached = memmem(bytes, message_size, kAttached, sizeof(kAttached) - 1) != nullptr;
      const bool detached = !attached && memmem(bytes, message_size, kDetached, sizeof(kDetached) - 1) != nullptr;
      if (attached || detached) {
        NSDictionary* d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSDictionary* params = [d isKindOfClass:NSDictionary.class] ? d[@"params"] : nil;
        NSString* child = [params isKindOfClass:NSDictionary.class] ? params[@"sessionId"] : nil;
        if ([child isKindOfClass:NSString.class] && [d[@"method"] isKindOfClass:NSString.class]) {
          if ([d[@"method"] isEqualToString:@"Target.attachedToTarget"]) {
            routes_->Add(ToStd(child), root);
          } else if ([d[@"method"] isEqualToString:@"Target.detachedFromTarget"]) {
            routes_->Remove(ToStd(child));
          }
        }
      }
      DewBrowser* b = browser_;
      NSString* rootID = ToNS(root);
      dispatch_async(dispatch_get_main_queue(), ^{
        [b onRoutedDevToolsMessage:data root:rootID];
      });
      return true;
    }
    void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                                int message_id,
                                bool success,
                                const void* result,
                                size_t result_size) override {
      std::string json(static_cast<const char*>(result), result_size);
      DewBrowser* b = browser_;
      if (!b) {
        return;
      }
      if (NSThread.isMainThread) {
        [b onDevToolsResult:message_id success:success json:json];
      } else {
        dispatch_async(dispatch_get_main_queue(), ^{
          [b onDevToolsResult:message_id success:success json:json];
        });
      }
    }
    void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                         const CefString& method,
                         const void* params,
                         size_t params_size) override {
      std::string m = method.ToString();
      std::string p(static_cast<const char*>(params), params_size);
      DewBrowser* b = browser_;
      dispatch_async(dispatch_get_main_queue(), ^{
        [b onDevToolsEvent:m params:p];
      });
    }

   private:
    __weak DewBrowser* browser_;
    std::shared_ptr<RoutedDevToolsSessions> routes_;
    IMPLEMENT_REFCOUNTING(Observer);
  };
  _devToolsRegistration = _cefBrowser->GetHost()->AddDevToolsMessageObserver(new Observer(self, _routedSessions));
}

- (void)executeDevToolsMethod:(NSString*)method
                   paramsJSON:(NSString*)paramsJSON
                   completion:(void (^)(NSString*, NSString*))completion {
  __weak DewBrowser* weakSelf = self;
  [self whenCreated:^{
    DewBrowser* s = weakSelf;
    if (!s || !s->_cefBrowser) {
      completion(nil, @"browser closed");
      return;
    }
    if (!IsStatelessDevToolsMethod(method)) {
      s->_devToolsPersistent = YES;
    }
    [s registerDevToolsObserver];
    CefRefPtr<CefDictionaryValue> params;
    if (paramsJSON.length) {
      CefRefPtr<CefValue> v = CefParseJSON(ToStd(paramsJSON), JSON_PARSER_RFC);
      if (v && v->GetType() == VTYPE_DICTIONARY) {
        params = v->GetDictionary();
      }
    }
    int mid = ++s->_nextDevToolsId;
    void (^done)(NSString*, NSString*) = [completion copy];
    s->_devToolsCallbacks[mid] = [done](bool ok, const std::string& json) {
      NSString* str = [[NSString alloc] initWithBytes:json.data() length:json.size() encoding:NSUTF8StringEncoding];
      if (ok) {
        done(str ?: @"{}", nil);
      } else {
        done(nil, str ?: @"devtools error");
      }
    };
    int sent = s->_cefBrowser->GetHost()->ExecuteDevToolsMethod(mid, ToStd(method), params);
    if (sent == 0) {
      s->_devToolsCallbacks.erase(mid);
      [s scheduleDevToolsDetachIfIdle];
      done(nil, @"ExecuteDevToolsMethod failed");
      return;
    }
    // Never leave a caller waiting forever (renderer hung, JS dialog open, promise never settles). Cancellable timer
    // avoids leaving a 20 s main-queue wakeup armed after fast DevTools replies.
    dispatch_source_t timeoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    const uint64_t timeoutNs = (uint64_t)(MAX(0.1, s->_devToolsTimeout) * NSEC_PER_SEC);
    dispatch_source_set_timer(timeoutTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutNs), DISPATCH_TIME_FOREVER,
                              NSEC_PER_SEC / 10);
    __weak dispatch_source_t weakTimer = timeoutTimer;
    dispatch_source_set_event_handler(timeoutTimer, ^{
      DewBrowser* s2 = weakSelf;
      if (!s2) {
        if (dispatch_source_t t = weakTimer) {
          dispatch_source_cancel(t);
        }
        return;
      }
      auto timerIt = s2->_devToolsTimers.find(mid);
      if (timerIt != s2->_devToolsTimers.end()) {
        dispatch_source_cancel(timerIt->second);
        s2->_devToolsTimers.erase(timerIt);
      }
      auto it = s2->_devToolsCallbacks.find(mid);
      if (it != s2->_devToolsCallbacks.end()) {
        DevToolsCallback cb = it->second;
        s2->_devToolsCallbacks.erase(it);
        Log("browser %ld: DevTools %s timed out", (long)s2->_handleIdentifier, method.UTF8String);
        cb(false, "{\"message\":\"timeout\"}");
        [s2 scheduleDevToolsDetachIfIdle];
      }
    });
    s->_devToolsTimers[mid] = timeoutTimer;
    dispatch_resume(timeoutTimer);
  }];
}

- (void)onDevToolsResult:(int)messageId success:(BOOL)success json:(const std::string&)json {
  auto timerIt = _devToolsTimers.find(messageId);
  if (timerIt != _devToolsTimers.end()) {
    dispatch_source_cancel(timerIt->second);
    _devToolsTimers.erase(timerIt);
  }
  auto it = _devToolsCallbacks.find(messageId);
  if (it == _devToolsCallbacks.end()) {
    return;
  }
  DevToolsCallback cb = it->second;
  _devToolsCallbacks.erase(it);
  cb(success, json);
  [self scheduleDevToolsDetachIfIdle];
}

- (void)onDevToolsEvent:(const std::string&)method params:(const std::string&)params {
  if (_devToolsEventHandler) {
    _devToolsEventHandler(ToNS(method), ToNS(params));
  }
}

- (void)setDevToolsEventHandler:(void (^)(NSString*, NSString*))handler {
  _devToolsEventHandler = [handler copy];
  if (handler) {
    [self registerDevToolsObserver];
  } else {
    [self scheduleDevToolsDetachIfIdle];
  }
}

- (BOOL)sendDevToolsMessage:(NSData*)json {
  if (!_cefBrowser) {
    return NO;
  }
  _devToolsPersistent = YES;
  [self registerDevToolsObserver];
  return _cefBrowser->GetHost()->SendDevToolsMessage(json.bytes, json.length);
}

- (void)routeDevToolsSession:(NSString*)sessionID handler:(void (^)(NSData*))handler {
  const std::string session = ToStd(sessionID);
  if (handler) {
    [self registerDevToolsObserver];
    _routedSessionHandlers[sessionID] = [handler copy];
    _routedSessions->Add(session, session);
  } else {
    [_routedSessionHandlers removeObjectForKey:sessionID];
    _routedSessions->RemoveRoot(session);
    [self scheduleDevToolsDetachIfIdle];
  }
}

- (void)onRoutedDevToolsMessage:(NSData*)message root:(NSString*)root {
  void (^handler)(NSData*) = _routedSessionHandlers[root];
  if (handler) {
    handler(message);
  }
}

- (void)enableAutoResizeMin:(NSSize)min max:(NSSize)max {
  _autoResize = YES;
  _autoResizeMin = min;
  _autoResizeMax = max;
  __weak DewBrowser* weakSelf = self;
  [self whenCreated:^{
    DewBrowser* s = weakSelf;
    if (s && s->_cefBrowser) {
      // CEF ignores new bounds while auto-resize is on: turn it off first (a no-op the first time).
      CefRefPtr<CefBrowserHost> host = s->_cefBrowser->GetHost();
      host->SetAutoResizeEnabled(false, CefSize(), CefSize());
      host->SetAutoResizeEnabled(true, CefSize((int)s->_autoResizeMin.width, (int)s->_autoResizeMin.height),
                                 CefSize((int)s->_autoResizeMax.width, (int)s->_autoResizeMax.height));
    }
  }];
}

- (void)evaluateJavaScript:(NSString*)script
               userGesture:(BOOL)userGesture
                completion:(void (^)(NSString*, NSString*))completion {
  if (_discarded) {
    completion(nil, @"the page is discarded");  // no document to run in until it loads again
    return;
  }
  NSDictionary* params = @{
    @"expression" : script ?: @"",
    @"returnByValue" : @YES,
    @"awaitPromise" : @YES,
    @"userGesture" : @(userGesture),
    @"allowUnsafeEvalBlockedByCSP" : @YES,
  };
  NSData* data = [NSJSONSerialization dataWithJSONObject:params options:0 error:nil];
  NSString* json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  [self executeDevToolsMethod:@"Runtime.evaluate"
                   paramsJSON:json
                   completion:^(NSString* result, NSString* error) {
                     if (!result) {
                       completion(nil, error ?: @"evaluate failed");
                       return;
                     }
                     NSDictionary* d = [NSJSONSerialization JSONObjectWithData:[result dataUsingEncoding:NSUTF8StringEncoding]
                                                                       options:0
                                                                         error:nil];
                     NSDictionary* exc = d[@"exceptionDetails"];
                     if (exc) {
                       NSString* msg = exc[@"exception"][@"description"] ?: exc[@"text"] ?: @"exception";
                       completion(nil, msg);
                       return;
                     }
                     NSDictionary* r = d[@"result"];
                     NSString* type = r[@"type"];
                     if ([type isEqualToString:@"undefined"] || !r) {
                       completion(nil, nil);
                       return;
                     }
                     id value = r[@"value"];
                     if (!value) {
                       // Non-serializable (DOM node, function...): report its description as a JSON string.
                       NSString* desc = r[@"description"] ?: type ?: @"";
                       NSData* enc = [NSJSONSerialization dataWithJSONObject:@[ desc ] options:0 error:nil];
                       NSString* arr = [[NSString alloc] initWithData:enc encoding:NSUTF8StringEncoding];
                       completion([arr substringWithRange:NSMakeRange(1, arr.length - 2)], nil);
                       return;
                     }
                     NSData* enc = [NSJSONSerialization dataWithJSONObject:@[ value ] options:0 error:nil];
                     NSString* arr = [[NSString alloc] initWithData:enc encoding:NSUTF8StringEncoding];
                     completion([arr substringWithRange:NSMakeRange(1, arr.length - 2)], nil);
                   }];
}

// MARK: Misc page actions

- (void)showDevTools {
  if (!_cefBrowser) {
    return;
  }
  CefWindowInfo info;
  CefBrowserSettings settings;
  _cefBrowser->GetHost()->ShowDevTools(info, nullptr, settings, CefPoint());
}

// Chrome's ⌥⌘J. CEF's ShowDevTools has no panel to pick, so Chrome's own command opens DevTools on its Console (the
// popup still goes through OnBeforeDevToolsPopup, so it's the same window as ShowDevTools'). An open one only comes
// forward, on the panel it's on: Chromium picks the panel when DevTools opens (`DevToolsWindow::DoAction` does nothing
// for kShowConsolePanel), in Chrome too. Run with Chrome commands allowed: the page's own ⌥⌘J never runs it
// (`Client::OnChromeCommand`).
- (void)showDevToolsConsole {
  [self runChromeCommand:IDC_DEV_TOOLS_CONSOLE];
}

// Chrome's ⌥⌘I (`ToggleDevToolsWindow(browser, Show)`): opens DevTools (docked by default, patch 0057), closes it when
// it's docked, brings its window forward when it's undocked. Without docking it's always a window: open or forward, as
// CEF's ShowDevTools did.
- (void)toggleDevTools {
  [self runChromeCommand:IDC_DEV_TOOLS];
}

- (void)runChromeCommand:(int)command {
  if (!_cefBrowser) {
    return;
  }
  DewEngineCore* engine = _engine;
  engine.allowChromeCommands = YES;
  _cefBrowser->GetHost()->ExecuteChromeCommand(command, CEF_WOD_CURRENT_TAB);
  engine.allowChromeCommands = NO;
}

- (void)printPage {
  if (_cefBrowser) {
    DewEngineCore* engine = _engine;
    engine.allowChromeCommands = YES;
    _cefBrowser->GetHost()->Print();
    engine.allowChromeCommands = NO;
  }
}

- (void)viewSource {
  if (!_url) {
    return;
  }
  // The address the page shows (a stand-in's is the address it stands in for, `DewBlockedPageShownURL`), so the new
  // tab opens its stand-in in turn rather than the stand-in's own source.
  NSURL* src = [NSURL URLWithString:[@"view-source:" stringByAppendingString:self.url.absoluteString]];
  [self onOpenURLFromTab:src disposition:DewDispositionNewForegroundTab userGesture:YES];
}

- (void)togglePictureInPicture {
  // Out of the page's Picture in Picture when it has one (its video's, or its Document Picture-in-Picture window: the
  // page reports both as one state, so the button that says "back" must close either). Else the largest playing,
  // PiP-capable video, one that's heard before a muted one (the media
  // session follows the heard one: the card's PiP and its pause act on the same video). requestPictureInPicture()
  // needs transient user activation, hence CDP Runtime.evaluate with userGesture:true.
  static NSString* const kScript =
      @"(async () => {"
       "  if (document.pictureInPictureElement) { await document.exitPictureInPicture(); return 'exited'; }"
       "  try { const w = window.documentPictureInPicture && documentPictureInPicture.window;"
       "    if (w) { w.close(); return 'exited-document'; } } catch (e) {}"
       "  const all = [];"
       "  const collect = (root) => { root.querySelectorAll('video').forEach(v => all.push(v));"
       "    root.querySelectorAll('*').forEach(e => { if (e.shadowRoot) collect(e.shadowRoot); }); };"
       "  collect(document);"
       "  const vids = all.filter(v => v.readyState > 0 && !v.disablePictureInPicture);"
       "  if (!vids.length) return 'no-video';"
       "  const area = v => { const r = v.getBoundingClientRect(); return r.width * r.height; };"
       "  const heard = v => !v.paused && !v.muted && v.volume > 0 ? 1 : 0;"
       "  vids.sort((a, b) => (b.paused ? 0 : 1) - (a.paused ? 0 : 1) || heard(b) - heard(a) || area(b) - area(a));"
       "  if (document.fullscreenElement) { await document.exitFullscreen(); await new Promise(r => setTimeout(r, 500)); }"
       "  await vids[0].requestPictureInPicture(); return 'entered';"
       "})()";
  // A private page's answer stays out of the log (`IsOffTheRecord`): its error text is the page's own.
  const bool offTheRecord = IsOffTheRecord(self, _cefBrowser);
  [self evaluateJavaScript:kScript
               userGesture:YES
                completion:^(NSString* json, NSString* error) {
                  if (offTheRecord) {
                    Log("togglePictureInPicture -> (private)");
                    return;
                  }
                  Log("togglePictureInPicture -> %s %s", json.UTF8String ?: "", error.UTF8String ?: "");
                }];
}

- (void)enterPictureInPictureAutomaticallyWithCompletion:(void (^)(BOOL entered))completion {
  // Automatic Picture in Picture, the page left playing: only the video heard now in the page's own document (playing,
  // not muted, volume above 0), drawn at least 100 x 100, the largest of them; never one the page marked
  // disablePictureInPicture (Chromium refuses those in requestPictureInPicture), never in the page's full screen, never
  // over Picture in Picture the page has already. It only opens one. Transient user activation, as for the toggle.
  static NSString* const kScript =
      @"(async () => {"
       "  if (document.pictureInPictureElement || document.fullscreenElement) return 'none';"
       "  try { if (window.documentPictureInPicture && documentPictureInPicture.window) return 'none'; } catch (e) {}"
       "  const all = [];"
       "  const collect = (root) => { root.querySelectorAll('video').forEach(v => all.push(v));"
       "    root.querySelectorAll('*').forEach(e => { if (e.shadowRoot) collect(e.shadowRoot); }); };"
       "  collect(document);"
       "  const area = v => { const r = v.getBoundingClientRect(); return r.width >= 100 && r.height >= 100 ? r.width * r.height : 0; };"
       "  const vids = all.filter(v => v.readyState > 0 && !v.paused && !v.ended && !v.muted && v.volume > 0"
       "    && !v.disablePictureInPicture && area(v) > 0);"
       "  if (!vids.length) return 'none';"
       "  vids.sort((a, b) => area(b) - area(a));"
       "  await vids[0].requestPictureInPicture(); return 'entered';"
       "})()";
  if (!_cefBrowser || _discarded) {
    completion(NO);
    return;
  }
  const bool offTheRecord = IsOffTheRecord(self, _cefBrowser);
  [self evaluateJavaScript:kScript
               userGesture:YES
                completion:^(NSString* json, NSString* error) {
                  if (offTheRecord) {
                    Log("enterPictureInPictureAutomatically -> (private)");
                  } else {
                    Log("enterPictureInPictureAutomatically -> %s %s", json.UTF8String ?: "", error.UTF8String ?: "");
                  }
                  BOOL entered = [json isEqualToString:@"\"entered\""];
                  dispatch_async(dispatch_get_main_queue(), ^{ completion(entered); });
                }];
}

- (void)exitPictureInPicture {
  // Leaving needs no user activation: sent to every frame (a video in another site's frame has its own document's
  // PiP), the Document Picture-in-Picture window closed from the main frame, which alone can open one.
  if (!_cefBrowser || _discarded) {
    return;
  }
  static NSString* const kVideo =
      @"try { if (document.pictureInPictureElement) document.exitPictureInPicture().catch(() => {}); } catch (e) {}";
  static NSString* const kDocument =
      @"try { const w = window.documentPictureInPicture && documentPictureInPicture.window; if (w) w.close(); } catch (e) {}";
  CefRefPtr<CefFrame> main = _cefBrowser->GetMainFrame();
  std::vector<CefString> ids;
  _cefBrowser->GetFrameIdentifiers(ids);
  for (const auto& fid : ids) {
    CefRefPtr<CefFrame> f = _cefBrowser->GetFrameByIdentifier(fid);
    if (!f || !f->IsValid()) {
      continue;
    }
    const bool isMain = main && f->GetIdentifier().ToString() == main->GetIdentifier().ToString();
    f->ExecuteJavaScript(ToStd(isMain ? [kVideo stringByAppendingString:kDocument] : kVideo), "", 0);
  }
}

- (void)exitFullscreen {
  if (_cefBrowser) {
    _cefBrowser->GetHost()->ExitFullscreen(true);
  }
}

- (void)captureSnapshotWithCompletion:(void (^)(NSImage*))completion {
  if (_awaitingDocument) {
    completion(nil);
    return;
  }
  __block BOOL done = NO;
  void (^finish)(NSImage*) = ^(NSImage* img) {
    if (done) {
      return;
    }
    done = YES;
    completion(img);
  };
  // Hidden pages produce no frames; don't wait forever.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    finish(nil);
  });
  [self executeDevToolsMethod:@"Page.captureScreenshot"
                   paramsJSON:@"{\"format\":\"png\",\"fromSurface\":true}"
                   completion:^(NSString* json, NSString* error) {
                     if (!json) {
                       finish(nil);
                       return;
                     }
                     NSDictionary* d = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                                       options:0
                                                                         error:nil];
                     NSData* png = [[NSData alloc] initWithBase64EncodedString:d[@"data"] ?: @"" options:0];
                     finish(png.length ? [[NSImage alloc] initWithData:png] : nil);
                   }];
}

- (BOOL)closeRequestedByApp {
  return _closeRequestedByApp;
}

- (void)close:(BOOL)force {
  if (_closed) {
    return;
  }
  if (_noDewSite && _cefBrowser) {
    g_noDewSites.erase(_cefBrowser->GetIdentifier());  // renderers started later needn't know it
  }
  _deferredCreate = nil;
  _closeRequestedByApp = YES;
  if (!_cefBrowser) {
    _pendingClose = YES;
    _pendingCloseForce = force;
    if (!_browserView && !_ghostWindow) {
      // Never created (e.g. aborted popup): finish synchronously.
      [self onBeforeClose];
    }
    return;
  }
  _cefBrowser->GetHost()->CloseBrowser(force);
}

// MARK: Chrome dialogs for internal browsers

// Chrome parents its confirmation dialogs (e.g. extension uninstall from the management page) to the browser's
// window and does not show them while that window is off screen. The ghost is alpha 0 and ignores the mouse, so
// ordering it in is invisible to the user and lets Chrome show the dialog: on an engine without patch 0032, where
// Chrome's own dialog asks the person (with 0032 Chrome asks Dew and makes none).
- (void)setGhostOnScreenForDialogs:(BOOL)on {
  if (!_ghostNSWindow || _closed) {
    return;
  }
  SetGhostOrderingAllowed(_ghostNSWindow, YES);
  if (on) {
    if (!_ghostNSWindow.isVisible) {
      [_ghostNSWindow orderWindow:NSWindowAbove relativeTo:0];
    }
  } else if (!_ghostVisible && _ghostNSWindow.isVisible) {
    [_ghostNSWindow orderOut:nil];
  }
  SetGhostOrderingAllowed(_ghostNSWindow, NO);
}

// MARK: Chrome Web Store install requests

static NSData* DewPNGData(NSData* data);

- (void)webStoreInstallRequested:(NSString*)json {
  NSDictionary* d = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  NSString* identifier = [d[@"id"] isKindOfClass:NSString.class] ? d[@"id"] : nil;
  NSNumber* seq = [d[@"seq"] isKindOfClass:NSNumber.class] ? d[@"seq"] : nil;
  if (identifier.length != 32 || !seq) {
    return;
  }
  NSString* name = [d[@"name"] isKindOfClass:NSString.class] ? d[@"name"] : identifier;
  NSMutableArray<NSString*>* permissions = [NSMutableArray array];
  for (id p in [d[@"permissions"] isKindOfClass:NSArray.class] ? d[@"permissions"] : @[]) {
    if ([p isKindOfClass:NSString.class]) {
      [permissions addObject:p];
    }
  }
  NSString* iconString = [d[@"icon"] isKindOfClass:NSString.class] ? d[@"icon"] : @"";
  NSString* manifest = [d[@"manifest"] isKindOfClass:NSString.class] ? d[@"manifest"] : nil;
  // A private page is off the record, where Chrome refuses installs (completeInstall: "Apps cannot be installed in
  // guest/incognito mode"): Dew asks, then installs it into the shared profile (every workspace's source; the private
  // page's own context runs the shared profile's extensions) and completes the page's call without Chrome.
  const BOOL privatePage = _profileKind == DewProfileKindIncognito && manifest.length;
  __weak DewBrowser* weakSelf = self;
  void (^respond)(BOOL) = ^(BOOL install) {
    DewBrowser* s2 = weakSelf;
    if (!s2 || s2->_closed) {
      return;
    }
    if (!install) {
      NSString* script = [NSString stringWithFormat:@"window.__dewInstallResume && window.__dewInstallResume(%@, false)", seq];
      [s2 evaluateJavaScript:script userGesture:YES completion:^(NSString*, NSString*){}];
      return;
    }
    [s2->_engine installWebStoreExtensionInSharedProfile:identifier
                                                manifest:manifest
                                                    name:name
                                              completion:^(BOOL installed, NSString*) {
                                                DewBrowser* s3 = weakSelf;
                                                if (!s3 || s3->_closed) {
                                                  return;
                                                }
                                                NSString* js = [NSString stringWithFormat:@"window.__dewInstallResume && window.__dewInstallResume(%@, %@)",
                                                                                          seq, installed ? @"'handled'" : @"false"];
                                                [s3 evaluateJavaScript:js userGesture:YES completion:^(NSString*, NSString*){}];
                                              }];
  };
  const dew::extprompts::StoreCall call = dew::extprompts::StoreCallOf(DewManifestIsPossibleTheme(manifest), privatePage);
  if (call == dew::extprompts::StoreCall::kDeclineTheme) {
    // A theme (or possibly one: a manifest Dew can't read with the key): never installed, on any engine. The page's call
    // ends as canceled, so the store's button is as it was, and the app says why.
    Log("webstore: %s is a theme; declined", identifier.UTF8String);
    respond(NO);
    DewExtensionInstallRequest* notice = [[DewExtensionInstallRequest alloc] initWithID:identifier
                                                                                 name:name
                                                                                 icon:nil
                                                                          permissions:@[]
                                                                              handler:nil];
    notice.declinedTheme = YES;
    [notice respondInstall:NO];  // already answered: any answer of the app's does nothing
    [_engine.delegate engine:_engine extensionInstallRequest:notice];
    return;
  }
  if (call == dew::extprompts::StoreCall::kToChrome) {
    // The page's call goes on now. With patch 0032 Chromium asks Dew itself once its own checks pass
    // (-chromeAsksInstall:), with what it will grant, and makes no dialog. An engine without the patch shows Chrome's
    // own dialog. Start the management observer now so builds with or without patch 0032 see the installed extension.
    [_engine ensureExtensionsManagementObserver];
    if (DewEngineAsksExtensionPrompts()) {
      if (!_storeInstallsAsked) {
        _storeInstallsAsked = [NSMutableDictionary dictionary];
      }
      _storeInstallsAsked[identifier] = @{ @"icon" : iconString, @"manifest" : manifest ?: @"" };
    }
    NSString* script = [NSString stringWithFormat:@"window.__dewInstallResume && window.__dewInstallResume(%@, true)", seq];
    [self evaluateJavaScript:script
                 userGesture:YES
                  completion:^(NSString* json, NSString* error) {
                    if (![json isEqualToString:@"true"]) {
                      Log("webstore: the page's install call couldn't resume (%s)", (json ?: error ?: @"no result").UTF8String);
                    }
                  }];
    return;
  }
  [self deliverInstallRequest:identifier name:name permissions:permissions icon:iconString final:NO respond:respond];
}

/// The app's install prompt for `identifier`, with the store's icon (`iconString`: a data: or https: URL, or empty).
- (void)deliverInstallRequest:(NSString*)identifier
                         name:(NSString*)name
                  permissions:(NSArray<NSString*>*)permissions
                         icon:(NSString*)iconString
                        final:(BOOL)final
                      respond:(void (^)(BOOL))respond {
  __weak DewBrowser* weakSelf = self;
  void (^deliver)(NSData*) = ^(NSData* icon) {
    DewBrowser* s = weakSelf;
    if (!s || s->_closed) {
      respond(NO);
      return;
    }
    DewExtensionInstallRequest* request = [[DewExtensionInstallRequest alloc] initWithID:identifier
                                                                                  name:name
                                                                                  icon:icon
                                                                           permissions:permissions
                                                                               handler:respond];
    request.finalConfirmation = final;
    [s->_engine.delegate engine:s->_engine extensionInstallRequest:request];
  };
  NSData* inlineIcon = nil;
  NSRange comma = [iconString rangeOfString:@","];
  if ([iconString hasPrefix:@"data:image/"] && comma.location != NSNotFound &&
      [[iconString substringToIndex:comma.location] hasSuffix:@";base64"]) {
    inlineIcon = [[NSData alloc] initWithBase64EncodedString:[iconString substringFromIndex:comma.location + 1]
                                                     options:NSDataBase64DecodingIgnoreUnknownCharacters];
  }
  NSURL* iconURL = [iconString hasPrefix:@"https://"] ? [NSURL URLWithString:iconString] : nil;
  if (inlineIcon || !iconURL) {
    deliver(DewPNGData(inlineIcon));
    return;
  }
  NSURLRequest* req = [NSURLRequest requestWithURL:iconURL cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:3];
  [[NSURLSession.sharedSession dataTaskWithRequest:req
                                 completionHandler:^(NSData* data, NSURLResponse*, NSError*) {
                                   dispatch_async(dispatch_get_main_queue(), ^{
                                     deliver(DewPNGData(data));
                                   });
                                 }] resume];
}

- (void)chromeAsksInstall:(DewChromeExtensionPrompt*)prompt {
  // Warm the extensions management observer while the user reads the prompt so onItemStateChanged is ready before approval.
  [_engine ensureExtensionsManagementObserver];
  NSString* identifier = prompt.extensionID;
  NSDictionary* asked = identifier.length ? _storeInstallsAsked[identifier] : nil;
  if (identifier.length) {
    [_storeInstallsAsked removeObjectForKey:identifier];
  }
  Log("webstore: Chrome asks to confirm the install of %s (%lu permission line(s); %s)", identifier.UTF8String,
      (unsigned long)prompt.lines.count, asked ? "the page's call" : "no call of the store's seen");
  NSString* manifest = asked[@"manifest"];
  __weak DewBrowser* weakSelf = self;
  void (^respond)(BOOL) = ^(BOOL install) {
    DewBrowser* s = weakSelf;
    if (!install || !s || s->_closed) {
      [prompt answer:NO];
      return;
    }
    [prompt answer:YES];
    [s->_engine ensureExtensionsManagementObserver];
    [s->_engine suppressPostInstallTabsFor:60];
    // Approved in a workspace with separate cookies: the shared profile (the source for every profile) gets it too, so
    // Dew lists it and the extension sync applies its workspace scope.
    if (s->_profileKind == DewProfileKindIsolated && manifest.length) {
      [s->_engine mirrorWebStoreInstallToSharedProfile:identifier
                                              manifest:manifest
                                                  name:prompt.name
                                           fromProfile:s->_profileIdentifier ?: @"default"];
    }
  };
  [self deliverInstallRequest:identifier
                         name:prompt.name
                  permissions:prompt.lines
                         icon:asked[@"icon"] ?: @""
                        final:YES
                      respond:respond];
}

static NSData* DewPNGData(NSData* data) {
  if (!data.length) {
    return nil;
  }
  NSBitmapImageRep* rep = [NSBitmapImageRep imageRepWithData:data];
  return rep ? [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] : nil;
}

// MARK: File drag test hook

- (BOOL)testDragFileOverPage:(NSString*)path {
  // The engine moves the page's WebContentsViewCocoa out of the ghost into its own host view.
  NSView* view = _webContentsView;
  if (![view respondsToSelector:@selector(draggingEntered:)]) {
    Log("test drag: no web contents view");
    return NO;
  }
  NSPasteboard* pb = [NSPasteboard pasteboardWithUniqueName];
  [pb clearContents];
  [pb writeObjects:@[ [NSURL fileURLWithPath:path] ]];
  DewTestDraggingInfo* info = [DewTestDraggingInfo new];
  info.pasteboard = pb;
  info.window = view.window;
  info.location = [view convertPoint:NSMakePoint(NSMidX(view.bounds), NSMidY(view.bounds)) toView:nil];
  NSDragOperation op = [(id<NSDraggingDestination>)view draggingEntered:info];
  if ([view respondsToSelector:@selector(draggingUpdated:)]) {
    op = [(id<NSDraggingDestination>)view draggingUpdated:info];
  }
  Log("test drag: %s over %s (%s in %s): op=%lu", path.lastPathComponent.UTF8String, NSStringFromClass(view.class).UTF8String,
      NSStringFromRect(view.frame).UTF8String, NSStringFromClass(view.window.class).UTF8String, (unsigned long)op);
  _testDraggingInfo = info;
  _testDragView = view;
  return YES;
}

- (void)testEndFileDrag {
  if (_testDragView && _testDraggingInfo && [_testDragView respondsToSelector:@selector(draggingExited:)]) {
    [(id<NSDraggingDestination>)_testDragView draggingExited:(id<NSDraggingInfo>)_testDraggingInfo];
  }
  _testDraggingInfo = nil;
  _testDragView = nil;
}

// MARK: Context menu test hooks

- (void)setContextMenuTestAutoSelect:(NSString*)title {
  _contextAutoSelect = [title copy];
  _contextAutoSelectArmed = YES;
}

- (void)recordContextMenuTitles:(NSArray<NSString*>*)titles {
  _lastContextMenu = [titles copy];
}

static NSMenuItem* FindMenuItem(NSMenu* menu, NSString* title) {
  for (NSMenuItem* it in menu.itemArray) {
    if ([it.title isEqualToString:title]) {
      return it;
    }
    if (it.submenu) {
      if (NSMenuItem* r = FindMenuItem(it.submenu, title)) {
        return r;
      }
    }
  }
  return nil;
}

- (NSInteger)takeContextMenuAutoSelectForTitles:(NSArray<NSString*>*)titles menu:(NSMenu*)menu {
  if (!_contextAutoSelectArmed) {
    return NSNotFound;
  }
  _contextAutoSelectArmed = NO;
  NSMenuItem* item = _contextAutoSelect ? FindMenuItem(menu, _contextAutoSelect) : nil;
  return item ? item.tag : -1;
}

// MARK: Diagnostics

static void DewDumpLayer(CALayer* layer, int depth, NSMutableString* out) {
  if (depth > 8) {
    return;
  }
  [out appendFormat:@"%*s[L %@ %@ hidden=%d opacity=%.2f contents=%d sublayers=%lu]\n", depth * 2, "",
                    NSStringFromClass(layer.class), NSStringFromRect(NSRectFromCGRect(layer.frame)), layer.hidden,
                    layer.opacity, layer.contents != nil, (unsigned long)layer.sublayers.count];
  for (CALayer* sub in layer.sublayers) {
    if ([sub.delegate isKindOfClass:NSView.class]) {
      continue;  // a subview's backing layer: dumped with the view
    }
    DewDumpLayer(sub, depth + 1, out);
  }
}

static void DewDumpView(NSView* v, int depth, NSMutableString* out) {
  if (depth > 10) {
    return;
  }
  CALayer* layer = v.layer;
  [out appendFormat:@"%*s%@ %@ hidden=%d wantsLayer=%d layer=%@%@ sublayers=%lu\n", depth * 2, "", NSStringFromClass(v.class),
                    NSStringFromRect(v.frame), v.hidden, v.wantsLayer, layer ? NSStringFromClass(layer.class) : @"-",
                    layer ? (layer.delegate == (id)v ? @"(backed)" : @"(hosted)") : @"", (unsigned long)layer.sublayers.count];
  for (CALayer* sub in layer.sublayers) {
    if (![sub.delegate isKindOfClass:NSView.class]) {
      DewDumpLayer(sub, depth + 1, out);
    }
  }
  for (NSView* sub in v.subviews) {
    DewDumpView(sub, depth + 1, out);
  }
}

- (NSString*)viewTreeDump {
  NSMutableString* out = [NSMutableString string];
  NSView* top = _hostView;
  for (int i = 0; i < 2 && top.superview; ++i) {
    top = top.superview;
  }
  if (top) {
    DewDumpView(top, 0, out);
  }
  if (_ghostNSWindow.contentView) {
    [out appendString:@"-- ghost content view --\n"];
    DewDumpView(_ghostNSWindow.contentView, 0, out);
  }
  return out;
}

- (NSDictionary<NSString*, id>*)debugInfo {
  NSMutableDictionary* d = [NSMutableDictionary dictionary];
  d[@"handle"] = @(_handleIdentifier);
  d[@"discarded"] = @(_discarded);
  d[@"awaitingDocument"] = @(_awaitingDocument);
  d[@"chromeAsksExtensionPrompts"] = @(DewEngineAsksExtensionPrompts());
  d[@"viewsDialogWindowsMade"] = @(DewViewsDialogWindowsMade());
  d[@"nativeFormSignalRenderer"] = _nativeFormSignalRenderer ?: @"";
  d[@"cefId"] = @(self.cefIdentifier);
  d[@"reparented"] = @(_compositorView.superview == _container && _webContentsView.superview == _container);
  // DevTools docked in the page (patch 0057): open at all, and where the web contents views are.
  d[@"devToolsOpen"] = @(_cefBrowser && _cefBrowser->GetHost()->HasDevTools());
  d[@"devToolsDocked"] = @([self hasDockedDevTools]);
  {
    NSMutableArray<NSView*>* inGhost = [NSMutableArray array];
    NSMutableArray<NSView*>* inContainer = [NSMutableArray array];
    CollectSubviewsOfClass(_ghostNSWindow.contentView, @"WebContentsViewCocoa", 0, inGhost);
    CollectSubviewsOfClass(_container, @"WebContentsViewCocoa", 0, inContainer);
    d[@"webContentsViewsInGhost"] = @(inGhost.count);
    d[@"webContentsViewsInContainer"] = @(inContainer.count);
  }
  d[@"reattachCount"] = @(_reattachCount);
  d[@"topColorSampleCount"] = @(_topColorSampleCount);
  d[@"devToolsPersistent"] = @(_devToolsPersistent);
  d[@"devToolsAttached"] = @(_devToolsRegistration != nullptr);
  d[@"pageWidthFitObserving"] = @(_pageWidthFitFrame != nullptr && !_pageWidthFitReply);
  d[@"topSampleGeometryDiscards"] = @(_topSampleGeometryDiscards);
  d[@"topSampleScrollDiscards"] = @(_topSampleScrollDiscards);
  d[@"pageScrolledFromTop"] = @(_pageScrolledFromTop);
  d[@"underBar"] = _underBarTop ? @"top" : _underBarColor ? _underBarColor.description : @"";
  d[@"acceptedTopKey"] = _acceptedTopKey ?: @"";
  d[@"pageScrollSettled"] = @(_pageScrollSettled);
  d[@"topSampleReuses"] = @(_topSampleReuses);
  d[@"topSampleBackoffs"] = @(_topSampleBackoffs);
  d[@"remoteAncestorArmAcks"] = @(_remoteAncestorArmAcks);
  d[@"topChurnInterval"] = @(_topChurnInterval);
  d[@"topSampleInputDeferrals"] = @(_topSampleInputDeferrals);
  d[@"topSampleProtectedHolds"] = @(_topSampleProtectedHolds);
  d[@"topSampleMotionHolds"] = @(_topSampleMotionHolds);
  d[@"hasProtectedVideo"] = @(_hasProtectedVideo);
  d[@"topSampleWanted"] = @(_topSampleWanted);
  d[@"lastTopSampleSurfaceWidth"] = @(_lastTopSampleSurfaceWidth);
  d[@"lastTopSampleExpectedWidth"] = @(_lastTopSampleExpectedWidth);
  d[@"topStripAnalysisMicros"] = @(_topStripAnalysisMicros);
  d[@"pagePictureCount"] = @(_pagePictureCount);
  d[@"pagePictureMicros"] = @(_pagePictureMicros);
  d[@"pagePictureBytes"] = @(_lastPictureData.length);
  d[@"unresponsiveReports"] = @(_unresponsiveReports);
  d[@"topEdgeMeasureMicros"] = @(_topEdgeMeasureMicros);
  d[@"pageColorReportCount"] = @(_pageColorReportCount);
  d[@"extensionPriority"] = dew::ExtensionPriorityMode();  // engine-wide: lease, broad or none
  int leased = 0, boosted = 0;
  if (dew::ExtensionLease().state && dew::ExtensionLease().state(&leased, &boosted)) {
    d[@"extensionLeases"] = @(leased);  // engine-wide (patch 0016)
    d[@"extensionLeaseBoostedWorkers"] = @(boosted);
  }
  d[@"reparentMs"] = @(_reparentedAtMs > 0 ? _reparentedAtMs - _createdAtMs : -1);
  if (_foreignWindow) {
    // Chrome's own UI must stay out of the host view: the web contents fill it exactly.
    d[@"foreignInsetTop"] = @(_insets.top);
    d[@"foreignInsets"] = [NSString stringWithFormat:@"t=%.0f l=%.0f b=%.0f r=%.0f", _insets.top, _insets.left,
                                                     _insets.bottom, _insets.right];
    d[@"foreignInsetsMeasured"] = @(_foreignInsetsMeasured);
    d[@"foreignInsetsFirst"] = [NSString stringWithFormat:@"t=%.0f l=%.0f b=%.0f r=%.0f", _firstInsets.top,
                                                          _firstInsets.left, _firstInsets.bottom, _firstInsets.right];
    d[@"foreignInsetsFirstZero"] = @(_foreignInsetsMeasured && _firstInsets.top < 0.5 && _firstInsets.left < 0.5 &&
                                     _firstInsets.bottom < 0.5 && _firstInsets.right < 0.5);
    d[@"foreignInsetMaxTop"] = @(_maxInsetTop);
    d[@"foreignInsetUpdates"] = @(_foreignInsetUpdates);
    d[@"foreignLayoutRateLimited"] = @(_foreignLayoutRateLimited);
    for (NSString* verdict in @[ @"kept", @"bubble", @"overlay" ]) {
      d[[@"chromeUIWindows." stringByAppendingString:verdict]] = _chromeUIWindows[verdict] ?: @0;
    }
    if (_webContentsView.superview == _container && _hostView) {
      NSRect inHost = [_hostView convertRect:_webContentsView.bounds fromView:_webContentsView];
      NSRect b = _hostView.bounds;
      d[@"webContentsInHost"] = NSStringFromRect(inHost);
      d[@"webContentsFillHost"] = @(fabs(NSMinX(inHost) - NSMinX(b)) < 1 && fabs(NSMinY(inHost) - NSMinY(b)) < 1 &&
                                    fabs(inHost.size.width - b.size.width) < 1 && fabs(inHost.size.height - b.size.height) < 1);
    }
  }
  d[@"ghostVisible"] = @(_ghostVisible);
  d[@"ghostWindowVisible"] = @(_ghostNSWindow.isVisible);
  d[@"ghostKeyCapable"] = @(_ghostNSWindow.canBecomeKeyWindow);
  d[@"ghostAlpha"] = @(_ghostNSWindow.alphaValue);
  d[@"ghostIsChild"] = @(_ghostNSWindow.parentWindow != nil);
  d[@"ghostParentIsHost"] = @(_ghostNSWindow.parentWindow == _hostView.window && _hostView.window != nil);
  d[@"ghostClass"] = _ghostNSWindow ? NSStringFromClass(object_getClass(_ghostNSWindow)) : @"";
  if (_ghostNSWindow) {
    d[@"ghostFrame"] = NSStringFromRect(_ghostNSWindow.frame);
  }
  if (_hostView.window) {
    NSRect r = [_hostView.window convertRectToScreen:[_hostView convertRect:_hostView.bounds toView:nil]];
    d[@"hostScreenFrame"] = NSStringFromRect(r);
  }
  d[@"wcvFrame"] = NSStringFromRect(_webContentsView.frame);
  // Chromium finds a page's Views widget, and the window for native sheets such as the system passkey sheet, only
  // through a NativeWidgetMacNSWindow. A reparented view lives in the app's own window (patch 0006 handles that).
  NSWindow* wcvWindow = _webContentsView.window;
  Class widgetWindowClass = NSClassFromString(@"NativeWidgetMacNSWindow");
  d[@"wcvWindowClass"] = wcvWindow ? NSStringFromClass(object_getClass(wcvWindow)) : @"";
  d[@"wcvWindowIsHost"] = @(wcvWindow != nil && wcvWindow == _hostView.window);
  d[@"wcvWindowIsViewsWidget"] = @(wcvWindow != nil && widgetWindowClass && [wcvWindow isKindOfClass:widgetWindowClass]);
  if (NSView* rwhv = _webContentsView ? FindSubviewOfClass(_webContentsView, @"RenderWidgetHostViewCocoa", 0) : nil) {
    d[@"rwhvFrame"] = NSStringFromRect(rwhv.frame);
    d[@"rwhvSuperIsWcv"] = @(rwhv.superview == _webContentsView);
    d[@"rwhvWindowIsHost"] = @(rwhv.window == _hostView.window && rwhv.window != nil);
    d[@"rwhvHidden"] = @(rwhv.isHiddenOrHasHiddenAncestor);
    d[@"wcvSubviews"] = @(_webContentsView.subviews.count);
  }
  d[@"containerFrame"] = NSStringFromRect(_container.frame);
  d[@"fillCorrections"] = @(_fillCorrections);
  d[@"hostViewFrame"] = NSStringFromRect(_hostView.frame);
  d[@"wcvHidden"] = @(_webContentsView.isHiddenOrHasHiddenAncestor);
  d[@"firstResponderInside"] = @(_hasFocus);
  d[@"focusReleasedOnHide"] = @(_focusReleasedOnHide);
  d[@"focusReleasedAfterHide"] = @(_focusReleasedAfterHide);
  d[@"keySearchesSkipped"] = @(g_keySearchesSkipped);
  d[@"current"] = @(_current);
  d[@"lastContextMenu"] = _lastContextMenu ?: @[];
  d[@"visible"] = @(_active);
  d[@"ghostIsKey"] = @(_ghostNSWindow.isKeyWindow);
  d[@"ghostOnActiveSpace"] = @(_ghostNSWindow.isOnActiveSpace);
  d[@"ghostBackingScale"] = @(_ghostNSWindow.backingScaleFactor);
  d[@"hostBackingScale"] = @(_hostView.window.backingScaleFactor);
  return d;
}

@end
