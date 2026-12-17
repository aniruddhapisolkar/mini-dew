// Showing a page's context menu (dew::Client::RunContextMenu). AppKit only, no CEF, so Tests/DewEngineTests can run it.
// It defines a class: import it from one file per binary (DewClient.mm in the engine).
#pragma once

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// Target of the menu's items, and its outcome reported once: the picked item's command, or a dismissed menu.
@interface DewContextMenuTarget : NSObject
- (instancetype)initWithPick:(void (^)(int command))pick cancel:(void (^)(void))cancel;
@property(nonatomic, readonly) BOOL done;
- (void)pick:(NSMenuItem*)item;
/// After the menu closed: a dismissed menu, unless an item was picked.
- (void)finish;
@end

@implementation DewContextMenuTarget {
  void (^_pick)(int);
  void (^_cancel)(void);
}

- (instancetype)initWithPick:(void (^)(int command))pick cancel:(void (^)(void))cancel {
  if ((self = [super init])) {
    _pick = [pick copy];
    _cancel = [cancel copy];
  }
  return self;
}

- (void)pick:(NSMenuItem*)item {
  if (_done) {
    return;
  }
  _done = YES;
  void (^pick)(int) = _pick;
  _pick = nil;
  _cancel = nil;
  pick((int)item.tag);
}

- (void)finish {
  if (_done) {
    return;
  }
  _done = YES;
  void (^cancel)(void) = _cancel;
  _pick = nil;
  _cancel = nil;
  cancel();
}
@end

/// The menu `DewShowContextMenu` is showing now, if any: its tracking loop runs inside a main-queue block, so a test
/// that opened it closes it itself (`+[DewBrowser testShownContextMenu]`).
static __weak NSMenu* DewShownContextMenu;

/// Shows `menu` at `point` in `host`, then reports a dismissed menu unless an item was picked. A host that isn't in a
/// window at this moment can't show a menu (AppKit throws): a background page, or one that left its window since the
/// right-click (its tab closed, another workspace shown, its mini-window closed). Its menu is reported dismissed instead,
/// as if the person had pressed Escape. Returns whether the menu was shown.
static inline BOOL DewShowContextMenu(NSMenu* menu, NSPoint point, NSView* _Nullable host, DewContextMenuTarget* target) {
  if (!host.window) {
    [target finish];
    return NO;
  }
  DewShownContextMenu = menu;
  [menu popUpMenuPositioningItem:nil atLocation:point inView:host];
  DewShownContextMenu = nil;
  [target finish];
  return YES;
}

NS_ASSUME_NONNULL_END
