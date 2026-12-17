// Renderer-side CefApp for Dew helper processes. Everything below is installed in each frame's main world only
// (never in extensions' isolated worlds).
//
// - window.dew.postMessage(name, body) → "dew.msg" process message → BrowserHandleDelegate.didReceiveScriptMessage
// - Dew user scripts (document start / end, all frames, Chrome match patterns) from the browser process
//   (extra_info at creation, "dew.scripts" updates later)
// - editable-focus tracking via CefRenderProcessHandler::OnFocusedNodeChanged (unspoofable) → "dew.focus"
// - media (audible / video / PiP) and page colors (theme-color, background, MIME type) → "dew.media" / "dew.colors".
//   The reporting functions are captured in closures and never exposed on window.
// - the main frame's document reached DOMContentLoaded, asked by the engine at each commit → "dew.content" (with this
//   renderer's pid).
// - "dew.ping" after a person's input to the page, answered at once on this (main) thread: a page stuck in its script
//   answers only once it gets going again (Dew's "not responding" watch, DewBrowser).
// - Chromium patch 0027: pages' frames at the display's rate or 60 Hz ("High refresh rate", live) ← the command line, then
//   "dew.hz" at each frame attach and change
// - Chromium patch 0026's native form signal, on while a page here runs Dew's field scripts → window.dew.nativeFormSignal
#include "helper_app.h"
#include "../DewEngine/Internal/DewMainFrameRate.h"
#include "../DewEngine/Internal/DewPatchExports.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

#include <cctype>
#include <climits>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>

#include <algorithm>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "include/cef_command_line.h"
#include "include/cef_load_handler.h"
#include "include/cef_parser.h"
#include "include/cef_render_process_handler.h"
#include "include/cef_task.h"
#include "include/cef_v8.h"

namespace dew {
namespace {

constexpr char kMsgScript[] = "dew.msg";
constexpr char kMsgFocus[] = "dew.focus";
constexpr char kMsgMedia[] = "dew.media";
constexpr char kMsgColors[] = "dew.colors";
constexpr char kMsgScripts[] = "dew.scripts";
constexpr char kMsgDrmWatch[] = "dew.drmwatch";  // WebKit routing's EME hooks on / silent, in the frame's documents
constexpr char kMsgPopupTarget[] = "dew.popuptarget";
constexpr char kMsgProcess[] = "dew.pid";
constexpr char kMsgEdited[] = "dew.edited";
constexpr char kMsgContent[] = "dew.content";
constexpr char kMsgPing[] = "dew.ping";
constexpr char kMsgShown[] = "dew.shown";
constexpr char kMsgSpeculativePreload[] = "dew.speculative";
constexpr char kMsgMediaControl[] = "dew.mediactl";
constexpr char kMsgNativeFormSignal[] = "dew.nfs";
constexpr char kMsgLangSample[] = "dew.langSample";
constexpr char kMsgInstallFieldScript[] = "dew.installFieldScript";
constexpr char kMsgPasswordStream[] = "dew.pwStream";
constexpr char kMsgPasswordDispatch[] = "dew.pwDispatch";
constexpr char kMsgAutofillDispatch[] = "dew.afDispatch";
constexpr char kMsgFieldRetire[] = "dew.fieldRetire";
constexpr char kMsgPageWidthFit[] = "dew.pageWidthFit";
constexpr char kMsgResizeAck[] = "dew.resizeAck";
// Developer mode's "Run this page without Dew" [site]: the site (registrable domain) whose documents get nothing of
// Dew's in this page, "" when off (`RunsWithoutDew`). Sent at frame creation and attach, and when it changes.
constexpr char kMsgNoDew[] = "dew.nodew";
constexpr char kMsgArmAncestors[] = "dew.armAncestors";
constexpr char kMsgArmSubframe[] = "dew.armSubframe";
constexpr char kMsgArmSubframeAck[] = "dew.armSubframeAck";
constexpr char kMsgAncestorsArmed[] = "dew.ancestorsArmed";

// The translator's page-language sample (`PageLanguageSample.script` in DewCore, kept equal by `make lint`): visible
// prose by block, `<html lang>`, the content-language meta and the page's "don't translate", as a JSON string; read
// without attaching a DevTools session / V8 Inspector to the renderer process.
const char kLangSampleScript[] = R"JS((function(){
  try {
    const de = document.documentElement, body = document.body;
    const no = n => !!n && (n.getAttribute('translate') || '').trim().toLowerCase() === 'no';
    const marked = n => !!n && !!n.classList && n.classList.contains('notranslate');
    let contentLanguage = null, noTranslate = no(de) || no(body) || marked(de) || marked(body);
    if (document.head) {
      for (const m of document.head.children) {
        if (m.tagName !== 'META') continue;
        const value = (m.getAttribute('content') ?? m.getAttribute('value') ?? '').trim().toLowerCase();
        if ((m.getAttribute('name') || '').toLowerCase() === 'google' && value === 'notranslate') noTranslate = true;
        if (contentLanguage === null && (m.getAttribute('http-equiv') || '').toLowerCase() === 'content-language') {
          contentLanguage = m.getAttribute('content');
        }
      }
    }
    const CODE = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'PRE', 'CODE', 'KBD', 'SAMP', 'TEXTAREA']);
    const BLOCK = 'p,li,td,th,dd,dt,blockquote,h1,h2,h3,h4,h5,h6,figcaption,caption,summary,label,button,a,article,' +
      'section,nav,header,footer,aside,main,div,form,body';
    // `display: contents` draws no box (checkVisibility() is false) while its children and text show.
    const boxless = el => getComputedStyle(el).display === 'contents';
    const blocks = new Map();
    let left = 4000, visited = 0;
    if (body) {
      const w = document.createTreeWalker(body, 5, {
        acceptNode(n) {
          visited++;
          if (n.nodeType !== 1) return 1;
          if (CODE.has(n.nodeName.toUpperCase()) || marked(n) || no(n)) return 2;
          if (n.checkVisibility && !n.checkVisibility()) return boxless(n) ? 3 : 2;
          return 3;
        }
      });
      let n;
      while (left > 0 && visited < 30000 && (n = w.nextNode())) {
        const el = n.parentElement;
        let s = n.nodeValue;
        if (s.length > left + 200) s = s.slice(0, left + 200);
        s = s.trim().slice(0, left);
        if (!s || !el) continue;
        if (el.checkVisibility && !el.checkVisibility({visibilityProperty: true}) &&
            !(boxless(el) && getComputedStyle(el).visibility !== 'hidden')) continue;
        const b = el.closest(BLOCK) || el;
        blocks.set(b, (blocks.get(b) || '') + s + ' ');
        left -= s.length + 1;
      }
    }
    return JSON.stringify({blocks: [...blocks.values()].map(s => s.trim()), lang: de ? de.getAttribute('lang') : null,
                           contentLanguage, noTranslate});
  } catch (e) {
    return null;
  }
})())JS";

// Created on the first idle sample after load, never at document start. The native callback lives
// in this closure only. A clean Actual Size reading releases the closure with no observers.
const char kPageWidthFit[] = R"JS(
(report => {
  'use strict';
  // Shift accessible media-query thresholds to compare the previous fit, current fit and
  // Actual Size. Opaque stylesheets, container queries and script-only layouts provide no
  // breakpoint signal here.
  const widthQueryChanges = (previous, viewport, actual) => {
    const offsets = [viewport - previous, viewport - actual].filter(offset => offset !== 0);
    if (!offsets.length) return false;
    const length = /[-+]?(?:\d*\.)?\d+(?:[a-z]+)?/.source;
    const operator = /\s*(?::|<=?|>=?|=)\s*/.source;
    const feature = new RegExp('\\(\\s*(?:(?:min-|max-)?width' + operator + length +
      '|' + length + operator + 'width(?:' + operator + length + ')?)\\s*\\)', 'gi');
    const value = new RegExp(length, 'gi');
    const checked = new Set();
    const changes = text => {
      if (!text || checked.has(text)) return false;
      checked.add(text);
      return offsets.some(offset => {
        const moved = text.replace(feature, part => part.replace(value, size =>
          'calc(' + (Number(size) === 0 ? '0px' : size) + ' + ' + offset + 'px)'));
        return moved !== text && matchMedia(text).matches !== matchMedia(moved).matches;
      });
    };
    const rulesChange = rules => Array.from(rules).some(rule =>
      (rule instanceof CSSMediaRule && changes(rule.media.mediaText)) ||
      (rule instanceof CSSImportRule && sheetChanges(rule.styleSheet)) ||
      (rule.cssRules && rulesChange(rule.cssRules)));
    const sheetChanges = sheet => {
      if (!sheet || sheet.disabled) return false;
      if (sheet.media.mediaText && !matchMedia(sheet.media.mediaText).matches) return changes(sheet.media.mediaText);
      if (changes(sheet.media.mediaText)) return true;
      try { return rulesChange(sheet.cssRules); }
      catch (error) {
        if (error.name !== 'SecurityError') throw error;
        return false;
      }
    };
    return Array.from(document.styleSheets).some(sheetChanges) || document.adoptedStyleSheets.some(sheetChanges);
  };
  const doc = document;
  let sizes, changes, idle, frame, quiet, tall, lastChange, lastReading, samplePending;
  let lastTallCheck = -Infinity;
  let observedChildren = [];
  const sameViewport = reading => innerWidth === reading.width && innerHeight === reading.height &&
    devicePixelRatio === reading.scale;
  const geometry = () => {
    if (doc !== document || doc.hidden || doc.readyState !== 'complete' || doc.fullscreenElement ||
        !['text/html', 'application/xhtml+xml'].includes(doc.contentType) || visualViewport?.scale !== 1) return null;
    return {width: innerWidth, height: innerHeight, scale: devicePixelRatio};
  };
  const read = (viewport, fitted) => {
    const root = doc.scrollingElement;
    if (!root || root.clientWidth < 1) return null;
    const client = root.clientWidth, content = root.scrollWidth;
    let locked = false;
    if (content > client || fitted) {
      const html = getComputedStyle(doc.documentElement).overflowX;
      const overflow = html === 'visible' && doc.body ? getComputedStyle(doc.body).overflowX : html;
      locked = overflow === 'hidden' || overflow === 'clip';
    }
    return {...viewport, client, content, locked};
  };
  const cancel = () => {
    if (idle !== undefined) cancelIdleCallback(idle);
    if (frame !== undefined) cancelAnimationFrame(frame);
    clearTimeout(quiet);
    clearTimeout(tall);
    idle = frame = quiet = tall = undefined;
    samplePending = false;
  };
  const stop = () => {
    cancel();
    sizes?.disconnect();
    changes?.disconnect();
    sizes = changes = undefined;
    observedChildren = [];
    lastReading = undefined;
    window.removeEventListener('pagehide', pageHidden);
  };
  const pageHidden = () => {
    stop();
    report(0, 0, 0, 0, 0, false, false, 0);
  };
  const recheck = () => {
    quiet = undefined;
    if (!lastReading || samplePending || !sameViewport(lastReading)) return;
    const remaining = 120 - (performance.now() - lastChange);
    if (remaining > 0) {
      quiet = setTimeout(recheck, remaining);
      return;
    }
    if (idle !== undefined) return;
    idle = requestIdleCallback(() => {
      idle = undefined;
      if (!lastReading || !sameViewport(lastReading) || !geometry()) return;
      const reading = read(lastReading, true);
      if (reading && (reading.content - reading.client !== lastReading.content - lastReading.client ||
          reading.locked !== lastReading.locked)) {
        lastReading = reading;
        report(0, 0, 0, 0, 0, false, true, 0);
      }
    }, {timeout: 300});
  };
  const layoutChanged = () => {
    // Pane motion and our own zoom changes are already handled by the browser.
    if (!lastReading || samplePending || !sameViewport(lastReading)) return;
    lastChange = performance.now();
    if (quiet === undefined) quiet = setTimeout(recheck, 120);
  };
  // A box that only grows taller (a feed) can still carry a deeper child that grows wider, such as
  // an auto-width image. Throttle that check to at most one every 2 s, never per frame; a growth while
  // the timer waits is covered by it.
  const grewTaller = () => {
    if (tall !== undefined) return;
    tall = setTimeout(() => {
      tall = undefined;
      lastTallCheck = performance.now();
      layoutChanged();
    }, Math.max(0, 2000 - (performance.now() - lastTallCheck)));
  };
  const observeChildren = () => {
    const next = [];
    // An out-of-flow ad can change scrollWidth without changing either root box. Watch a bounded
    // set of body children on already overflowing pages, without traversing the feed.
    for (let child = doc.body?.firstElementChild; child && next.length < 16; child = child.nextElementSibling) {
      next.push(child);
      if (!observedChildren.includes(child)) sizes.observe(child, {box: 'border-box'});
    }
    for (const child of observedChildren) if (!next.includes(child)) sizes.unobserve(child);
    observedChildren = next;
  };
  const observe = () => {
    if (sizes) return;
    const boxes = new WeakMap();
    sizes = new ResizeObserver(entries => {
      let widthChanged = false, heightChanged = false;
      for (const {target, borderBoxSize, contentRect} of entries) {
        // Physical sizes of both boxes: padding or a border can move either one alone (a padded child
        // widens its border box; a padded fixed-width body narrows its content box). A logical inline size
        // is the height in vertical writing modes; the mode is read once, when the box is first seen.
        const seen = boxes.get(target);
        const vertical = seen ? seen.vertical : !getComputedStyle(target).writingMode.startsWith('horizontal');
        const border = borderBoxSize?.[0];
        const box = {vertical, width: contentRect.width, height: contentRect.height,
                     borderWidth: border ? (vertical ? border.blockSize : border.inlineSize) : contentRect.width,
                     borderHeight: border ? (vertical ? border.inlineSize : border.blockSize) : contentRect.height};
        if (seen && (seen.width !== box.width || seen.borderWidth !== box.borderWidth)) widthChanged = true;
        else if (seen && (seen.height !== box.height || seen.borderHeight !== box.borderHeight)) heightChanged = true;
        boxes.set(target, box);
      }
      if (widthChanged) layoutChanged();
      else if (heightChanged) grewTaller();
    });
    sizes.observe(doc.documentElement);
    if (doc.body) sizes.observe(doc.body);
    observeChildren();
    // Track scroll-lock changes on the root and direct body inserts only. No subtree observer.
    changes = new MutationObserver(records => {
      if (records.some(record => record.type === 'childList')) observeChildren();
      layoutChanged();
    });
    const attributes = {attributes: true, attributeFilter: ['class', 'style', 'hidden']};
    changes.observe(doc.documentElement, attributes);
    if (doc.body) changes.observe(doc.body, {...attributes, childList: true});
  };

  return (query, expectedScale, width, height, actualWidth, fitted, previousWidth) => {
    if (!query) { stop(); return; }
    cancel();
    window.addEventListener('pagehide', pageHidden, {once: true});
    samplePending = true;
    const expires = performance.now() + 300;
    const schedule = () => { idle = requestIdleCallback(sample, {timeout: 300}); };
    const sample = () => {
      idle = undefined;
      const viewport = geometry();
      if (viewport && (Math.abs(viewport.width - width) > 2 || Math.abs(viewport.height - height) > 2 ||
          (expectedScale && Math.abs(viewport.scale - expectedScale) > 0.003)) && performance.now() < expires) {
        frame = requestAnimationFrame(() => { frame = undefined; schedule(); });
        return;
      }
      samplePending = false;
      const matched = viewport && Math.abs(viewport.width - width) <= 2 && Math.abs(viewport.height - height) <= 2 &&
        (!expectedScale || Math.abs(viewport.scale - expectedScale) <= 0.003);
      const reading = matched ? read(viewport, fitted) : null;
      if (!reading) {
        if (!sizes) stop();
        report(query, 0, 0, 0, 0, false, Boolean(sizes), 0);
        return;
      }
      const keep = fitted || reading.content > reading.client;
      if (keep) {
        lastReading = reading;
        observe();
      } else {
        stop();
      }
      let responsive = false;
      if (!reading.locked && actualWidth > 0 && previousWidth > 0) {
        try { responsive = widthQueryChanges(previousWidth, reading.width, actualWidth); }
        catch (_) { /* An unreadable query does not invalidate the width sample. */ }
      }
      report(query, reading.locked ? 1 : 2, reading.client, reading.content, reading.scale, responsive, keep, reading.width);
    };
    schedule();
  };
})
)JS";

// Measurement only (renderers get the app's environment): DEW_ENGINE_NO_PAGE_SCRIPTS=1 adds none
// of Dew's user scripts, focus reports or edit / media / color observers to pages (the DOM-loaded report, the print
// hold and extension popups' shim stay). Without the color observer the top-color capture may wait for scroll state
// it never gets. Each of these leaves out one of them:
// DEW_ENGINE_NO_COLOR_OBSERVER=1, DEW_ENGINE_NO_EDIT_OBSERVER=1, DEW_ENGINE_NO_MEDIA_OBSERVER=1,
// DEW_ENGINE_NO_FOCUS_REPORTS=1, and DEW_ENGINE_SKIP_SCRIPTS=name[,name] the user scripts named (dew-passwords,
// dew-autofill, dew-notification-filter…; a shared prelude such as dew-fields, the field detector, runs only with a
// script that needs it, so skipping dew-passwords and dew-autofill leaves it out too). With DEW_ENGINE_NO_FOCUS_REPORTS
// keys typed into a page don't reach it: the app takes them for its own shortcuts, not knowing a field is being edited
// (for runs that send no real keys only).
const bool kNoPageScripts = getenv("DEW_ENGINE_NO_PAGE_SCRIPTS") != nullptr;
const bool kNoColorObserver = kNoPageScripts || getenv("DEW_ENGINE_NO_COLOR_OBSERVER") != nullptr;
const bool kNoEditObserver = kNoPageScripts || getenv("DEW_ENGINE_NO_EDIT_OBSERVER") != nullptr;
const bool kNoMediaObserver = kNoPageScripts || getenv("DEW_ENGINE_NO_MEDIA_OBSERVER") != nullptr;
const bool kNoFocusReports = kNoPageScripts || getenv("DEW_ENGINE_NO_FOCUS_REPORTS") != nullptr;
const std::string kSkipScripts =
    getenv("DEW_ENGINE_SKIP_SCRIPTS") ? "," + std::string(getenv("DEW_ENGINE_SKIP_SCRIPTS")) + "," : "";
bool SkipScript(const std::string& name) {
  return kNoPageScripts || (!kSkipScripts.empty() && kSkipScripts.find("," + name + ",") != std::string::npos);
}

// A Dew export of the loaded CEF framework by its name without the prefix (dew::PatchExport; nullptr if it has
// none), and how the lookup went in `lookup`.
void* FrameworkExport(const char* symbol, std::string& lookup) {
  // CefScopedLibraryLoader loaded the framework (RTLD_LOCAL): reopen that image under the name dyld knows it by, as
  // the engine does for the other Dew patch exports (DewRequests.mm's FrameworkHandle). Only the framework binary
  // itself: in a helper, CefScopedSandboxContext has loaded the framework's Libraries/libcef_sandbox.dylib first, and
  // that image (no such export) would come first in dyld's list. If a no-load reopen gives no handle, a plain reopen
  // with the library loader's own flags, which finds the loaded image.
  lookup = "no framework image";
  std::string skipped;  // images inside the framework that aren't its binary, ahead of it
  for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
    const char* image_name = _dyld_get_image_name(i);
    if (!image_name) {
      continue;
    }
    const char* tail = strstr(image_name, "/Chromium Embedded Framework.framework/");
    const size_t len = strlen(image_name);
    constexpr char kBinary[] = "/Chromium Embedded Framework";
    if (!tail) {
      continue;
    }
    if (len < sizeof(kBinary) - 1 || strcmp(image_name + len - (sizeof(kBinary) - 1), kBinary) != 0) {
      skipped += std::string(skipped.empty() ? "" : ", ") + (strrchr(image_name, '/') + 1);
      continue;
    }
    dlerror();
    void* handle = dlopen(image_name, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD);
    if (!handle) {
      const char* e = dlerror();
      lookup = std::string("dlopen(NOLOAD) failed: ") + (e ? e : "?");
      handle = dlopen(image_name, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
    }
    if (!handle) {
      const char* e = dlerror();
      lookup += std::string("; dlopen failed: ") + (e ? e : "?");
      continue;
    }
    dlerror();
    if (void* found = dew::PatchExport(handle, symbol)) {
      lookup = std::string(lookup.rfind("dlopen(NOLOAD) failed", 0) == 0 ? "found by a plain reopen after " + lookup
                                                                          : "found by a no-load reopen") +
               (skipped.empty() ? "" : "; skipped before it: " + skipped);
      return found;
    }
    const char* e = dlerror();
    lookup = std::string("no symbol in ") + image_name + ": " + (e ? e : "?");
  }
  return nullptr;
}

// Chromium patch 0027 ("High refresh rate", live): with ThrottleMainFrameTo60Hz on (the engine turns it on for every
// renderer when it has the patch), dew_main_frame_full_rate_v1(1) lets this renderer's pages draw at the display's
// rate, and 0 holds them to 60 Hz again, from their next frame. The browser process sends the rate on the command line
// (kMainFrameFullRateSwitch, only when the switch is live), then at each frame attach and each change (kMsgMainFrameRate).
// A PDF renderer (--pdf-renderer) stays at full rate whatever it's sent (DewMainFrameRate.h).
using MainFrameFullRateFn = int (*)(int full_rate);
constexpr char kMainFrameFullRateSwitch[] = "dew-main-frame-full-rate";
constexpr char kMsgMainFrameRate[] = "dew.hz";

bool IsPdfRenderer() {
  static const bool pdf = [] {
    CefRefPtr<CefCommandLine> command_line = CefCommandLine::GetGlobalCommandLine();
    return command_line && command_line->HasSwitch("pdf-renderer");
  }();
  return pdf;
}

void SetMainFrameFullRate(bool full_rate) {
  static const MainFrameFullRateFn fn = [] {
    std::string lookup;
    return reinterpret_cast<MainFrameFullRateFn>(FrameworkExport("main_frame_full_rate_v1", lookup));
  }();
  if (fn) {
    fn(full_rate ? 1 : 0);
  }
}

// Chromium patch 0026 (docs/engine-cef-patches/pending/0026-COVERAGE.md): Blink's form signal (a form, an
// <input> or a <select> added, moved, re-associated or taken away) posts one task per frame that calls
// `__dewFields.engineWake()`, so the field detector's watch needs no page-wide childList observer while nothing on the
// page is being watched. The engine's renderer keeps it off until this process calls the export with 1. Found weakly
// (an engine without 0026 has no such symbol, and the scripts keep design B's observer). Measurement only:
// DEW_ENGINE_NO_NATIVE_FORM_SIGNAL=1 never looks it up, so the scripts run design B on a 0026 engine.
const bool kNoNativeFormSignal = getenv("DEW_ENGINE_NO_NATIVE_FORM_SIGNAL") != nullptr;
// 0026 v2: an engine with v2 also exports
// dew_native_form_signal_v2, and the signal goes on in its narrow mode (2): Blink wakes a frame only once it has
// shown a candidate field (a password box, a field in a form, a form-less field with an autocomplete token), and as v1
// from then on in that document, so a frame with no field (a to-do list) gets no wake at all. Always called by name:
// the app never relies on what an engine's v1 export means. DEW_ENGINE_FORM_SIGNAL=v1 (measurement) asks for v1's
// broad filter (1) on the same engine. An engine without the v2 export gets v1's switch, exactly as before.
const int kFormSignalRequestedMode = [] {
  const char* v = getenv("DEW_ENGINE_FORM_SIGNAL");
  if (v && strcmp(v, "v1") == 0) {
    return 1;
  }
  if (v && strcmp(v, "v2") == 0) {
    return 2;
  }
  return 3;
}();
// The prelude Dew's login and address / card scripts share (`FieldDetector.prelude`): a page running a script that
// names it runs the watch the signal wakes.
constexpr char kFieldsPrelude[] = "dew-fields";
// Late injection of the field detector + login/autofill scripts when patch 0026's native form signal is active:
// frames with no forms or candidate fields avoid parsing and evaluating ~102 KB of JS at document start, and instead
// run a ~1.5 KB keeper that loads the full scripts synchronously on the first Blink form wake, trusted field
// focus/pointerdown, form submit, subframe offset/dispatch message, or direct API/dispatch call.
// DEW_FIELDS_INJECT=start restores eager document-start evaluation for A/B comparison.
const bool kFieldsInjectStart = [] {
  const char* v = getenv("DEW_FIELDS_INJECT");
  return v && strcmp(v, "start") == 0;
}();

using NativeFormSignalFn = int (*)(int enable);
// 0026 v2's switch (0 off, 1 broad, 2 narrow; answers 2), 0040 v3's switch (mode 3: coalesced narrow + skip Chrome's
// own AutofillAgent dynamic extraction when Dew owns autofill; answers 3), 0051 v4's switch (O(1) zero-alloc Blink
// classifier; answers 4), C++ wake callback, and counters, found beside v1's.
using NativeFormSignalV2Fn = int (*)(int mode);
using NativeFormSignalV3Fn = int (*)(int mode);
using NativeFormSignalV4Fn = int (*)(int mode);
using NativeFormSignalV2StatsFn = void (*)(uint64_t* out);
using SetFormWakeCallbackFn = int (*)(void (*cb)(uint64_t token_hi, uint64_t token_lo));
using FocusedControlIsCandidateFn = bool (*)(uint64_t token_hi, uint64_t token_lo);
NativeFormSignalV2Fn& NativeFormSignalV2Export() {
  static NativeFormSignalV2Fn fn = nullptr;
  return fn;
}
NativeFormSignalV3Fn& NativeFormSignalV3Export() {
  static NativeFormSignalV3Fn fn = nullptr;
  return fn;
}
NativeFormSignalV4Fn& NativeFormSignalV4Export() {
  static NativeFormSignalV4Fn fn = nullptr;
  return fn;
}
NativeFormSignalV2StatsFn& NativeFormSignalV2StatsExport() {
  static NativeFormSignalV2StatsFn fn = nullptr;
  return fn;
}
SetFormWakeCallbackFn& SetFormWakeCallbackExport() {
  static SetFormWakeCallbackFn fn = nullptr;
  return fn;
}
SetFormWakeCallbackFn& SetFormResetCallbackExport() {
  static SetFormWakeCallbackFn fn = nullptr;
  return fn;
}
FocusedControlIsCandidateFn& FocusedControlIsCandidateExport() {
  static FocusedControlIsCandidateFn fn = nullptr;
  return fn;
}
// How the lookup went, for the report to the app (kMsgNativeFormSignal): "found by …" (and the framework images it
// skipped), "off by DEW_ENGINE_NO_NATIVE_FORM_SIGNAL", "no framework image", "dlopen… failed: <dlerror>" or
// "no symbol in <image>: <dlerror>".
std::string& NativeFormSignalLookup() {
  static std::string lookup;
  return lookup;
}
NativeFormSignalFn NativeFormSignalExport() {
  static const NativeFormSignalFn fn = []() -> NativeFormSignalFn {
    std::string& lookup = NativeFormSignalLookup();
    if (kNoNativeFormSignal) {
      lookup = "off by DEW_ENGINE_NO_NATIVE_FORM_SIGNAL";
      return nullptr;
    }
    // CefScopedLibraryLoader loaded the framework (RTLD_LOCAL): reopen that image under the name dyld knows it by, as
    // the engine does for the other Dew patch exports (DewRequests.mm's FrameworkHandle). Only the framework binary
    // itself: in a helper, CefScopedSandboxContext has loaded the framework's Libraries/libcef_sandbox.dylib first, and
    // that image (no such export) would come first in dyld's list (seen in a release engine: the old first-match lookup found
    // nothing, so no page got the flag). If a no-load reopen gives no handle, a plain reopen with the library
    // loader's own flags, which finds the loaded image.
    lookup = "no framework image";
    std::string skipped;  // images inside the framework that aren't its binary, ahead of it
    for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
      const char* name = _dyld_get_image_name(i);
      if (!name) {
        continue;
      }
      const char* tail = strstr(name, "/Chromium Embedded Framework.framework/");
      const size_t len = strlen(name);
      constexpr char kBinary[] = "/Chromium Embedded Framework";
      if (!tail) {
        continue;
      }
      if (len < sizeof(kBinary) - 1 || strcmp(name + len - (sizeof(kBinary) - 1), kBinary) != 0) {
        skipped += std::string(skipped.empty() ? "" : ", ") + (strrchr(name, '/') + 1);
        continue;
      }
      dlerror();
      void* handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD);
      if (!handle) {
        const char* e = dlerror();
        lookup = std::string("dlopen(NOLOAD) failed: ") + (e ? e : "?");
        handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
      }
      if (!handle) {
        const char* e = dlerror();
        lookup += std::string("; dlopen failed: ") + (e ? e : "?");
        continue;
      }
      dlerror();
      auto found = reinterpret_cast<NativeFormSignalFn>(dew::PatchExport(handle, "native_form_signal_v1"));
      if (found) {
        NativeFormSignalV2Export() =
            reinterpret_cast<NativeFormSignalV2Fn>(dew::PatchExport(handle, "native_form_signal_v2"));
        NativeFormSignalV3Export() =
            reinterpret_cast<NativeFormSignalV3Fn>(dew::PatchExport(handle, "native_form_signal_v3"));
        NativeFormSignalV4Export() =
            reinterpret_cast<NativeFormSignalV4Fn>(dew::PatchExport(handle, "native_form_signal_v4"));
        NativeFormSignalV2StatsExport() =
            reinterpret_cast<NativeFormSignalV2StatsFn>(dew::PatchExport(handle, "native_form_signal_v2_stats"));
        SetFormWakeCallbackExport() =
            reinterpret_cast<SetFormWakeCallbackFn>(dew::PatchExport(handle, "set_form_wake_callback_v1"));
        SetFormResetCallbackExport() =
            reinterpret_cast<SetFormWakeCallbackFn>(dew::PatchExport(handle, "set_form_reset_callback_v1"));
        FocusedControlIsCandidateExport() = reinterpret_cast<FocusedControlIsCandidateFn>(
            dew::PatchExport(handle, "blink_focused_control_is_candidate_v1"));
        lookup = std::string(lookup.rfind("dlopen(NOLOAD) failed", 0) == 0 ? "found by a plain reopen after " + lookup
                                                                            : "found by a no-load reopen") +
                 (skipped.empty() ? "" : "; skipped before it: " + skipped);
        return found;
      }
      const char* e = dlerror();
      lookup = std::string("no symbol in ") + name + ": " + (e ? e : "?");
    }
    return nullptr;
  }();
  return fn;
}

SetFormWakeCallbackFn ResolveFormResetCallbackExport() {
  static const SetFormWakeCallbackFn fn = []() -> SetFormWakeCallbackFn {
    if (SetFormResetCallbackExport()) {
      return SetFormResetCallbackExport();
    }
    for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
      const char* name = _dyld_get_image_name(i);
      if (!name) {
        continue;
      }
      const char* tail = strstr(name, "/Chromium Embedded Framework.framework/");
      const size_t len = strlen(name);
      constexpr char kBinary[] = "/Chromium Embedded Framework";
      if (!tail || len < sizeof(kBinary) - 1 || strcmp(name + len - (sizeof(kBinary) - 1), kBinary) != 0) {
        continue;
      }
      void* handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD);
      if (!handle) {
        handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
      }
      if (!handle) {
        continue;
      }
      auto found = reinterpret_cast<SetFormWakeCallbackFn>(dew::PatchExport(handle, "set_form_reset_callback_v1"));
      if (found) {
        SetFormResetCallbackExport() = found;
        return found;
      }
    }
    return nullptr;
  }();
  return fn;
}

using CaptureMediaHookFn = int (*)();
CaptureMediaHookFn CaptureMediaHookExport() {
  static const CaptureMediaHookFn fn = []() -> CaptureMediaHookFn {
    if (getenv("DEW_ENGINE_NO_NATIVE_MEDIA_HOOK") != nullptr) {
      return nullptr;
    }
    for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
      const char* name = _dyld_get_image_name(i);
      if (!name) {
        continue;
      }
      const char* tail = strstr(name, "/Chromium Embedded Framework.framework/");
      const size_t len = strlen(name);
      constexpr char kBinary[] = "/Chromium Embedded Framework";
      if (!tail || len < sizeof(kBinary) - 1 || strcmp(name + len - (sizeof(kBinary) - 1), kBinary) != 0) {
        continue;
      }
      void* handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_NOLOAD);
      if (!handle) {
        handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
      }
      if (!handle) {
        continue;
      }
      if (auto found = reinterpret_cast<CaptureMediaHookFn>(dew::PatchExport(handle, "capture_media_hook_v1"))) {
        return found;
      }
    }
    return nullptr;
  }();
  return fn;
}

// Patch 0056: native Blink hooks replacing per-frame JS bootstrap hooks (broken-link repair, trusted input, print hold,
// media wake, and subframe form submit / recent trusted input). Each falls back cleanly to JS when absent or disabled.
const bool kNoNativeBootstrap = getenv("DEW_ENGINE_NO_NATIVE_BOOTSTRAP") != nullptr;

using NativeBrokenLinkRepairFn = int (*)(int enable);
using SetTokenCallbackFn = int (*)(void (*cb)(uint64_t token_hi, uint64_t token_lo));
using SetFormSubmitCallbackFn = int (*)(void (*cb)(uint64_t token_hi, uint64_t token_lo, int kind));
using FrameHadRecentTrustedInputFn = int (*)(uint64_t token_hi, uint64_t token_lo, int window_ms);
using NativePrintHoldFn = int (*)(int enable);
using SetFrameShownFn = int (*)(uint64_t token_hi, uint64_t token_lo, int shown);
using SetFrameNativeHooksFn = int (*)(uint64_t token_hi, uint64_t token_lo, int flags);
using RegisterMediaWakeFn = int (*)(void (*cb)(uint64_t token_hi, uint64_t token_lo, int kind));
using CaptureMediaHooksV2Fn = int (*)();

constexpr int kDewHookBrokenLink = 1 << 0;
constexpr int kDewHookPrintHold = 1 << 1;

struct NativeBootstrapExports {
  NativeBrokenLinkRepairFn broken_link = nullptr;
  SetTokenCallbackFn trusted_input = nullptr;
  SetFormSubmitCallbackFn form_submit = nullptr;
  FrameHadRecentTrustedInputFn recent_input = nullptr;
  NativePrintHoldFn print_hold = nullptr;
  SetFrameShownFn set_frame_shown = nullptr;
  SetFrameNativeHooksFn set_frame_native_hooks = nullptr;
  RegisterMediaWakeFn media_wake = nullptr;
  CaptureMediaHooksV2Fn capture_media_v2 = nullptr;
  bool broken_link_active = false;
  bool edit_active = false;
  bool form_submit_active = false;
  bool print_hold_active = false;
  bool media_wake_active = false;
  bool form_wake_active = false;
};

NativeBootstrapExports& NativeBootstrap() {
  static NativeBootstrapExports ex = [] {
    NativeBootstrapExports out;
    if (kNoNativeBootstrap) {
      return out;
    }
    std::string lookup;
    out.set_frame_native_hooks =
        reinterpret_cast<SetFrameNativeHooksFn>(FrameworkExport("set_frame_native_hooks_v1", lookup));
    if (getenv("DEW_ENGINE_NO_NATIVE_BROKEN_LINK") == nullptr) {
      out.broken_link =
          reinterpret_cast<NativeBrokenLinkRepairFn>(FrameworkExport("native_broken_link_repair_v1", lookup));
    }
    if (getenv("DEW_ENGINE_NO_NATIVE_EDIT") == nullptr) {
      out.trusted_input =
          reinterpret_cast<SetTokenCallbackFn>(FrameworkExport("set_trusted_input_callback_v1", lookup));
    }
    out.form_submit =
        reinterpret_cast<SetFormSubmitCallbackFn>(FrameworkExport("set_form_submit_callback_v1", lookup));
    out.recent_input = reinterpret_cast<FrameHadRecentTrustedInputFn>(
        FrameworkExport("frame_had_recent_trusted_input_v1", lookup));
    if (getenv("DEW_ENGINE_NO_NATIVE_PRINT_HOLD") == nullptr) {
      out.print_hold = reinterpret_cast<NativePrintHoldFn>(FrameworkExport("native_print_hold_v1", lookup));
      out.set_frame_shown = reinterpret_cast<SetFrameShownFn>(FrameworkExport("set_frame_shown_v1", lookup));
    }
    if (getenv("DEW_ENGINE_NO_NATIVE_MEDIA_WAKE") == nullptr) {
      out.media_wake = reinterpret_cast<RegisterMediaWakeFn>(FrameworkExport("register_media_wake_v1", lookup));
      out.capture_media_v2 =
          reinterpret_cast<CaptureMediaHooksV2Fn>(FrameworkExport("capture_media_hooks_v2", lookup));
    }
    return out;
  }();
  return ex;
}

bool NativePasskeyGateActive();
bool NativeBrokenLinkRepairActive() { return NativeBootstrap().broken_link_active; }
bool NativeEditObserverActive() { return NativeBootstrap().edit_active; }
bool NativePrintHoldActive() { return NativeBootstrap().print_hold_active; }
bool NativeMediaWakeActive() { return NativeBootstrap().media_wake_active; }
// Single predicate gating zero-JS subframe bootstrap and native subframe field arming: every required native hook
// (including the native passkey gate, submit/focus callbacks, recent-input query, and candidate probe) must be live.
bool NativeSubframeBootstrapActive() {
  const auto& nb = NativeBootstrap();
  return NativePasskeyGateActive() && nb.broken_link_active && nb.edit_active && nb.print_hold_active &&
         nb.media_wake_active && nb.form_wake_active && nb.form_submit_active && nb.recent_input != nullptr &&
         FocusedControlIsCandidateExport() != nullptr;
}

struct FrameTokenKey {
  uint64_t hi = 0;
  uint64_t lo = 0;
  bool operator==(const FrameTokenKey& o) const { return hi == o.hi && lo == o.lo; }
};

struct FrameTokenKeyHash {
  size_t operator()(const FrameTokenKey& k) const noexcept {
    return static_cast<size_t>(k.hi ^ (k.lo * 0x9e3779b97f4a7c15ULL));
  }
};

bool ParseFrameTokenHex(const std::string& frame_id, uint64_t* out_hi, uint64_t* out_lo) {
  const size_t dash = frame_id.rfind('-');
  if (dash == std::string::npos || frame_id.size() - dash - 1 != 32) {
    return false;
  }
  auto parse16 = [](const char* p, uint64_t* out) -> bool {
    uint64_t v = 0;
    for (int i = 0; i < 16; ++i) {
      const unsigned char c = static_cast<unsigned char>(p[i]);
      uint64_t d = 0;
      if (c >= '0' && c <= '9') {
        d = static_cast<uint64_t>(c - '0');
      } else if (c >= 'A' && c <= 'F') {
        d = static_cast<uint64_t>(c - 'A' + 10);
      } else if (c >= 'a' && c <= 'f') {
        d = static_cast<uint64_t>(c - 'a' + 10);
      } else {
        return false;
      }
      v = (v << 4) | d;
    }
    *out = v;
    return true;
  };
  return parse16(frame_id.c_str() + dash + 1, out_hi) && parse16(frame_id.c_str() + dash + 17, out_lo);
}

struct ParsedMatchPattern {
  bool all_urls = false;
  bool valid = false;
  std::string scheme;  // "*" or literal scheme
  std::string host;    // "*", exact host, or base domain when subdomain_wildcard is true
  bool subdomain_wildcard = false;
  std::string path;    // glob pattern
};

ParsedMatchPattern ParseMatchPattern(const std::string& pattern) {
  ParsedMatchPattern out;
  if (pattern == "<all_urls>") {
    out.all_urls = true;
    out.valid = true;
    return out;
  }
  size_t pse = pattern.find("://");
  if (pse == std::string::npos) {
    return out;
  }
  out.scheme = pattern.substr(0, pse);
  std::string prest = pattern.substr(pse + 3);
  size_t pslash = prest.find('/');
  std::string phost = prest.substr(0, pslash);
  out.path = pslash == std::string::npos ? "/*" : prest.substr(pslash);
  if (phost.rfind("*.", 0) == 0) {
    out.subdomain_wildcard = true;
    out.host = phost.substr(2);
  } else {
    out.host = std::move(phost);
  }
  out.valid = true;
  return out;
}

struct ParsedURLParts {
  bool valid = false;
  std::string_view scheme;
  std::string_view host;
  std::string_view path;
};

ParsedURLParts ParseURLView(const std::string& url) {
  ParsedURLParts out;
  std::string_view sv(url);
  size_t se = sv.find("://");
  if (se == std::string_view::npos) {
    return out;
  }
  out.scheme = sv.substr(0, se);
  std::string_view rest = sv.substr(se + 3);
  size_t slash = rest.find('/');
  std::string_view host = slash == std::string_view::npos ? rest : rest.substr(0, slash);
  out.path = slash == std::string_view::npos ? std::string_view("/") : rest.substr(slash);
  size_t at = host.find('@');
  if (at != std::string_view::npos) {
    host = host.substr(at + 1);
  }
  size_t colon = host.find(':');
  if (colon != std::string_view::npos) {
    host = host.substr(0, colon);
  }
  out.host = host;
  out.valid = true;
  return out;
}

struct UserScript {
  std::string name;
  std::string source;
  bool start = false;
  bool all_frames = false;
  // Also blank and srcdoc frames, matched by the origin they inherit (`UserScript.matchAboutBlank`).
  bool match_about_blank = false;
  std::vector<ParsedMatchPattern> matches;
  // A prelude shared by name with other scripts (`UserScript.Prelude` in DewCore): evaluated once per context, on its
  // own, before the first document-start script naming it (see OnContextCreated). `source` is the script without it.
  std::string prelude;
  std::shared_ptr<const std::string> prelude_source;
};

static const std::shared_ptr<const std::vector<UserScript>>& EmptyScripts() {
  static const auto kEmpty = std::make_shared<const std::vector<UserScript>>();
  return kEmpty;
}

// A document that committed into the window of its frame's initial empty document (`SetUpKeptWindowDocument`): its
// setup runs once `document` is it, in a microtask after the commit (timers after, a few, should it not be yet).
constexpr char kKeptWindowSetUp[] = R"JS((function (setUp) {
  var tries = 0;
  function go() {
    var url = document.URL;
    if (url !== 'about:blank' && url !== '') { setUp(); return; }
    if (++tries < 20) setTimeout(go, 0);
  }
  Promise.resolve().then(go);
}))JS";

// Suppresses web notifications in a hidden preloading spare browser before any page script executes, even when the
// site has saved notification permission or the app setting is `.all` / `.currentWorkspace`. Controlled solely by
// `DEW_MSG_SPECULATIVE_PRELOAD` (never `shown`), so adoption permanently clears it and background tabs keep working.
constexpr char kSpareNotificationMute[] = R"JS((function (isSpeculativePreload) {
  try {
    const win = window;
    const wrapped = new WeakSet();
    const listened = new WeakSet();
    const wrap = () => {
      const Native = win.Notification;
      if (typeof Native === 'function' && !wrapped.has(Native)) {
        const ET = win.EventTarget || EventTarget;
        const Wrapped = new Proxy(Native, {
          construct(target, args, newTarget) {
            if (isSpeculativePreload()) {
              const opts = args[1] || {};
              const inert = new ET();
              Object.assign(inert, {
                title: String(args[0] ?? ''), body: opts.body || '', tag: opts.tag || '',
                data: opts.data ?? null, icon: opts.icon || '',
                onclick: null, onclose: null, onerror: null, onshow: null, close() {}
              });
              return inert;
            }
            return Reflect.construct(target, args, newTarget === Wrapped ? target : newTarget);
          }
        });
        wrapped.add(Wrapped);
        try { Object.defineProperty(win, 'Notification', { value: Wrapped, writable: true, configurable: true }); } catch (e) {}
      }
      const Reg = win.ServiceWorkerRegistration;
      const show = Reg && Reg.prototype && Reg.prototype.showNotification;
      if (typeof show === 'function' && !wrapped.has(show)) {
        const wrappedShow = function (...args) {
          if (isSpeculativePreload()) return Promise.resolve();
          return Reflect.apply(show, this, args);
        };
        wrapped.add(wrappedShow);
        try { Reg.prototype.showNotification = wrappedShow; } catch (e) {}
      }
      if (document && document.readyState === 'loading' && !listened.has(document)) {
        listened.add(document);
        document.addEventListener('DOMContentLoaded', wrap, { once: true });
      }
    };
    wrap();
    return wrap;
  } catch (e) {}
}))JS";

struct BrowserData {
  int version = -1;
  std::shared_ptr<const std::vector<UserScript>> scripts = EmptyScripts();
  int popup_target_tab = 0;  // hosted extension popup: chrome.tabs shims resolve to this tab
  int popup_target_window = 0;
  // A hosted extension side panel: "current window" follows the page in front (Chrome's last focused) at each call.
  bool popup_target_follows = false;
  // The target is a private page (an off-the-record profile of its own, invisible to Chrome's tabs API): its URL and
  // title stand in for it.
  bool popup_target_private = false;
  // The target is a private page the extension sees (Chromium patch 0052): no stand-in, and a tab the popup opens goes
  // to the page's window, as Chrome's popup in an Incognito window opens its tabs there.
  bool popup_target_incognito = false;
  std::string popup_target_url;
  std::string popup_target_title;
  // Whether Dew shows the page (the print hold): -1 not told (Chromium's visibilityState decides), 0 / 1.
  int shown = -1;
  // Active hidden command-bar preload: -1 not told, 0 false (normal / adopted tab), 1 true (speculatively preloading).
  // Synced via `DEW_MSG_SPECULATIVE_PRELOAD` and never coupled to `shown`, so backgrounded adopted tabs keep notifications.
  int speculative_preload = -1;
  // WebKit routing is on: the media observer's EME hooks report protected playback's failures. -1 not told, 0 / 1: the
  // browser's "dew.drmwatch" (sent at each frame attach and on a toggle) wins over the page's creation-time extra_info.
  int drm_watch = -1;
  // Patch 0026: this page ran the field scripts at some point. Its documents loaded then keep their native-path watch
  // after the scripts are taken away (Dew Keychain switched off), so the renderer's signal stays on for them.
  bool field_watch = false;
  // Last `kMsgNativeFormSignal` diagnostic string reported for this browser (dedupes per-navigation IPC).
  std::string last_nfs_report;
};

// The lowercase host of `url` without a trailing dot ("" for none).
std::string HostOfURL(const std::string& url) {
  CefURLParts parts;
  if (url.empty() || !CefParseURL(url, parts)) {
    return "";
  }
  std::string host = CefString(&parts.host).ToString();
  for (char& ch : host) {
    ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
  }
  while (!host.empty() && host.back() == '.') {
    host.pop_back();
  }
  return host;
}

// `host` is `site` or one of its subdomains.
bool HostInSite(const std::string& host, const std::string& site) {
  if (host.empty() || site.empty()) {
    return false;
  }
  return host == site ||
         (host.size() > site.size() && host.compare(host.size() - site.size(), site.size(), site) == 0 &&
          host[host.size() - site.size() - 1] == '.');
}

std::vector<UserScript> ParseScripts(CefRefPtr<CefListValue> list) {
  std::vector<UserScript> out;
  if (!list) {
    return out;
  }
  // A prelude's source comes once, with the first script naming it.
  std::map<std::string, std::shared_ptr<const std::string>> preludes;
  for (size_t i = 0; i < list->GetSize(); ++i) {
    CefRefPtr<CefDictionaryValue> d = list->GetDictionary(i);
    if (!d) {
      continue;
    }
    UserScript s;
    s.name = d->GetString("name");
    s.source = d->GetString("source");
    s.start = d->GetBool("start");
    s.all_frames = d->GetBool("allFrames");
    s.match_about_blank = d->GetBool("matchAboutBlank");
    if (CefRefPtr<CefListValue> m = d->GetList("matches")) {
      s.matches.reserve(m->GetSize());
      for (size_t j = 0; j < m->GetSize(); ++j) {
        s.matches.push_back(ParseMatchPattern(m->GetString(j).ToString()));
      }
    }
    if (d->HasKey("prelude")) {
      s.prelude = d->GetString("prelude");
      if (d->HasKey("preludeSource") && !s.prelude.empty() && !preludes.count(s.prelude)) {
        preludes[s.prelude] = std::make_shared<const std::string>(d->GetString("preludeSource").ToString());
      }
    }
    out.push_back(std::move(s));
  }
  for (auto& s : out) {
    auto p = preludes.find(s.prelude);
    if (p != preludes.end()) {
      s.prelude_source = p->second;
    } else {
      s.prelude.clear();
    }
  }
  return out;
}

bool GlobMatch(std::string_view pattern, std::string_view text) {
  size_t p = 0, t = 0, star = std::string_view::npos, mark = 0;
  while (t < text.size()) {
    if (p < pattern.size() && pattern[p] == text[t]) {
      ++p;
      ++t;
    } else if (p < pattern.size() && pattern[p] == '*') {
      star = p++;
      mark = t;
    } else if (star != std::string_view::npos) {
      p = star + 1;
      t = ++mark;
    } else {
      return false;
    }
  }
  while (p < pattern.size() && pattern[p] == '*') {
    ++p;
  }
  return p == pattern.size();
}

// Chrome extension match patterns: "<all_urls>", "scheme://host/path" with '*' wildcards (zero allocations per check).
bool MatchesParsedPattern(const ParsedMatchPattern& m, const ParsedURLParts& u) {
  if (!m.valid || !u.valid) {
    return false;
  }
  if (m.all_urls) {
    return u.scheme == "http" || u.scheme == "https" || u.scheme == "file";
  }
  if (m.scheme == "*") {
    if (u.scheme != "http" && u.scheme != "https") {
      return false;
    }
  } else if (m.scheme != u.scheme) {
    return false;
  }
  if (m.host != "*") {
    if (m.subdomain_wildcard) {
      const bool exact = (u.host == m.host);
      const bool sub =
          !exact && u.host.size() > m.host.size() + 1 &&
          u.host[u.host.size() - m.host.size() - 1] == '.' &&
          u.host.compare(u.host.size() - m.host.size(), m.host.size(), m.host) == 0;
      if (!exact && !sub) {
        return false;
      }
    } else if (m.host != u.host) {
      return false;
    }
  }
  return GlobMatch(m.path, u.path);
}

bool ScriptApplies(const UserScript& s, const ParsedURLParts& parsed, bool is_http_or_https, bool is_main) {
  if (!is_main && !s.all_frames) {
    return false;
  }
  if (s.matches.empty()) {
    return is_http_or_https;
  }
  for (const auto& m : s.matches) {
    if (MatchesParsedPattern(m, parsed)) {
      return true;
    }
  }
  return false;
}

bool IsAboutSrcdocURL(const std::string& url) {
  return url == "about:srcdoc" || url.rfind("about:srcdoc#", 0) == 0 || url.rfind("about:srcdoc?", 0) == 0;
}

bool IsAboutBlankOrSrcdocURL(const std::string& url) {
  return url.empty() || url == "about:blank" || url.rfind("about:blank#", 0) == 0 ||
         url.rfind("about:blank?", 0) == 0 || IsAboutSrcdocURL(url);
}

// Applies the document's committed HTML security origin to field scripts (dew-passwords / dew-autofill):
// - rejects opaque sandboxed frames (empty security origin, even if their URL is https://...),
// - matches same-origin non-sandboxed about:srcdoc (including #fragment / ?query) iframes against their inherited http(s) origin.
bool FieldScriptApplies(const UserScript& s,
                        const std::string& url,
                        const ParsedURLParts& parsed,
                        bool is_http_or_https,
                        const std::string& sec_origin,
                        bool is_main) {
  // A script that asks for blank, srcdoc and blob frames (a fresh iframe, a blob: document) runs there by the http(s)
  // origin the frame inherits; an opaque one (sandboxed) has none and gets nothing.
  if (s.match_about_blank && (IsAboutBlankOrSrcdocURL(url) || url.rfind("blob:", 0) == 0)) {
    if (sec_origin.empty()) {
      return false;
    }
    const std::string inherited_url = sec_origin + "/";
    const ParsedURLParts inherited = ParseURLView(inherited_url);
    const bool inherited_http = inherited.valid && (inherited.scheme == "http" || inherited.scheme == "https");
    return inherited_http && ScriptApplies(s, inherited, inherited_http, is_main);
  }
  if (s.prelude != kFieldsPrelude) {
    return ScriptApplies(s, parsed, is_http_or_https, is_main);
  }
  if (sec_origin.empty()) {
    return false;
  }
  if (IsAboutSrcdocURL(url)) {
    // Keep inherited_url alive while ParseURLView's string_views are inspected by ScriptApplies.
    const std::string inherited_url = sec_origin + "/";
    const ParsedURLParts inherited = ParseURLView(inherited_url);
    const bool inherited_http = inherited.valid && (inherited.scheme == "http" || inherited.scheme == "https");
    return ScriptApplies(s, inherited, inherited_http, is_main);
  }
  return ScriptApplies(s, parsed, is_http_or_https, is_main);
}

static constexpr size_t kMaxFieldBodyBytes = 8192;

// Converts a bounded, null-prototype report object directly from V8 own data properties into a CefValue tree for
// native CefWriteJSON serialization — never invoking page-replaceable JSON.stringify or Object.prototype.toJSON.
bool V8FieldValueToCefValue(CefRefPtr<CefV8Value> val, int depth, CefRefPtr<CefValue>& out) {
  if (!val || depth > 2) {
    return false;
  }
  if (val->IsNull()) {
    out = CefValue::Create();
    out->SetNull();
    return true;
  }
  if (val->IsBool()) {
    out = CefValue::Create();
    out->SetBool(val->GetBoolValue());
    return true;
  }
  if (val->IsInt()) {
    out = CefValue::Create();
    out->SetInt(val->GetIntValue());
    return true;
  }
  if (val->IsUInt()) {
    const uint32_t u = val->GetUIntValue();
    out = CefValue::Create();
    if (u <= static_cast<uint32_t>(INT_MAX)) {
      out->SetInt(static_cast<int>(u));
    } else {
      out->SetDouble(static_cast<double>(u));
    }
    return true;
  }
  if (val->IsDouble()) {
    const double d = val->GetDoubleValue();
    if (!std::isfinite(d)) {
      return false;
    }
    out = CefValue::Create();
    out->SetDouble(d);
    return true;
  }
  if (val->IsString()) {
    CefString s = val->GetStringValue();
    if (s.length() > kMaxFieldBodyBytes) {
      return false;
    }
    out = CefValue::Create();
    out->SetString(s);
    return true;
  }
  if (val->IsArray()) {
    if (depth != 1) {
      return false;
    }
    const int len = val->GetArrayLength();
    if (len < 0 || len > 64) {
      return false;
    }
    CefRefPtr<CefListValue> list = CefListValue::Create();
    for (int i = 0; i < len; ++i) {
      CefRefPtr<CefV8Value> elem = val->GetValue(i);
      if (!elem || !elem->IsString()) {
        return false;
      }
      CefString es = elem->GetStringValue();
      if (es.length() > 256) {
        return false;
      }
      list->SetString(i, es);
    }
    out = CefValue::Create();
    out->SetList(list);
    return true;
  }
  if (val->IsObject() && !val->IsFunction()) {
    if (depth >= 2) {
      return false;
    }
    std::vector<CefString> keys;
    if (!val->GetKeys(keys) || keys.size() > 32) {
      return false;
    }
    CefRefPtr<CefDictionaryValue> dict = CefDictionaryValue::Create();
    for (const CefString& k : keys) {
      if (k.empty() || k.length() > 64) {
        return false;
      }
      CefRefPtr<CefV8Value> prop = val->GetValue(k);
      if (!prop || prop->IsUndefined()) {
        continue;
      }
      CefRefPtr<CefValue> child;
      if (!V8FieldValueToCefValue(prop, depth + 1, child)) {
        return false;
      }
      dict->SetValue(k, child);
    }
    out = CefValue::Create();
    out->SetDictionary(dict);
    return true;
  }
  return false;
}

// Private C++ reporter handed ONLY to installed dew-passwords / dew-autofill closures as a lexical argument
// (never reachable on window or window.dew). Serializes typed V8 own properties natively via CefWriteJSON so page
// code replacing JSON.stringify before lazy installation can never tamper with authenticated field reports.
class NativeFieldPostFn : public CefV8Handler {
 public:
  using ReportFn = std::function<bool(const std::string& channel,
                                      const std::string& fkey,
                                      CefRefPtr<CefV8Context> ctx,
                                      bool use_retiring,
                                      std::string* out_sec_origin,
                                      std::string* out_doc_nonce)>;
  NativeFieldPostFn(std::string channel, std::string fkey, ReportFn report_fn)
      : channel_(std::move(channel)), fkey_(std::move(fkey)), report_fn_(std::move(report_fn)) {}
  bool Execute(const CefString& name,
               CefRefPtr<CefV8Value> object,
               const CefV8ValueList& arguments,
               CefRefPtr<CefV8Value>& retval,
               CefString& exception) override {
    retval = CefV8Value::CreateUndefined();
    if (!report_fn_ || arguments.empty() || !arguments[0] || !arguments[0]->IsObject() ||
        arguments[0]->IsArray() || arguments[0]->IsFunction()) {
      return true;
    }
    CefRefPtr<CefValue> root;
    if (!V8FieldValueToCefValue(arguments[0], 0, root) || !root || root->GetType() != VTYPE_DICTIONARY) {
      return true;
    }
    const std::string body = CefWriteJSON(root, JSON_WRITER_DEFAULT).ToString();
    if (body.empty() || body.size() > kMaxFieldBodyBytes) {
      return true;
    }
    const bool use_retiring =
        arguments.size() >= 2 && arguments[1] && arguments[1]->IsBool() && arguments[1]->GetBoolValue();
    CefRefPtr<CefV8Context> ctx = CefV8Context::GetCurrentContext();
    CefRefPtr<CefFrame> frame = ctx ? ctx->GetFrame() : nullptr;
    if (!ctx || !ctx->IsValid() || !frame || !frame->IsValid() || frame->GetIdentifier().ToString() != fkey_) {
      return true;
    }
    std::string sec_origin, doc_nonce;
    if (!report_fn_(channel_, fkey_, ctx, use_retiring, &sec_origin, &doc_nonce) ||
        sec_origin.empty() || doc_nonce.empty()) {
      return true;
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgScript);
    CefRefPtr<CefListValue> args = msg->GetArgumentList();
    args->SetString(0, channel_);
    args->SetString(1, body);
    args->SetString(2, sec_origin);
    args->SetString(3, doc_nonce);
    frame->SendProcessMessage(PID_BROWSER, msg);
    return true;
  }

 private:
  std::string channel_;
  std::string fkey_;
  ReportFn report_fn_;
  IMPLEMENT_REFCOUNTING(NativeFieldPostFn);
};

// Tracks a deferred password-dispatch IPC reply whose delayed Dew Agent submit click runs in a 120ms timer, ensuring
// `submitted` reflects whether the live click actually ran (and flushing `submitted: false` on frame/context teardown).
struct PendingSubmitReply {
  CefRefPtr<CefFrame> frame;
  CefRefPtr<CefV8Context> context;
  int query = 0;
  CefRefPtr<CefDictionaryValue> base_dict;
  bool armed = false;
  bool early_called = false;
  bool early_submitted = false;
  bool early_incomplete = false;
  bool resolved = false;

  void Send(bool submitted, bool incomplete = false) {
    if (resolved) {
      return;
    }
    resolved = true;
    if (!frame || !frame->IsValid()) {
      return;
    }
    CefRefPtr<CefDictionaryValue> dict = base_dict ? base_dict->Copy(false) : CefDictionaryValue::Create();
    dict->SetBool("submitted", submitted);
    if (incomplete) {
      dict->SetBool("incomplete", true);
      dict->Remove("button");
    }
    CefRefPtr<CefValue> out = CefValue::Create();
    out->SetDictionary(dict);
    const std::string json = CefWriteJSON(out, JSON_WRITER_DEFAULT).ToString();
    CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgPasswordDispatch);
    CefRefPtr<CefListValue> rargs = reply->GetArgumentList();
    rargs->SetInt(0, query);
    rargs->SetBool(1, true);
    rargs->SetString(2, json);
    frame->SendProcessMessage(PID_BROWSER, reply);
  }
};

class SubmitDoneFn : public CefV8Handler {
 public:
  using CleanupFn = std::function<void(PendingSubmitReply*)>;
  SubmitDoneFn(std::shared_ptr<PendingSubmitReply> pending, CleanupFn cleanup)
      : pending_(std::move(pending)), cleanup_(std::move(cleanup)) {}
  bool Execute(const CefString& name,
               CefRefPtr<CefV8Value> object,
               const CefV8ValueList& arguments,
               CefRefPtr<CefV8Value>& retval,
               CefString& exception) override {
    retval = CefV8Value::CreateUndefined();
    if (!pending_ || pending_->resolved) {
      return true;
    }
    const bool did_click =
        !arguments.empty() && arguments[0] && arguments[0]->IsBool() && arguments[0]->GetBoolValue();
    const bool form_changed =
        (arguments.size() >= 2 && arguments[1] && arguments[1]->IsBool() && arguments[1]->GetBoolValue()) ||
        !did_click;
    if (!pending_->armed) {
      pending_->early_called = true;
      pending_->early_submitted = did_click;
      pending_->early_incomplete = form_changed;
      return true;
    }
    pending_->Send(did_click, form_changed);
    if (cleanup_) {
      cleanup_(pending_.get());
    }
    return true;
  }

 private:
  std::shared_ptr<PendingSubmitReply> pending_;
  CleanupFn cleanup_;
  IMPLEMENT_REFCOUNTING(SubmitDoneFn);
};

// Monotonic kernel-clock deadline check passed privately to fill dispatchers so a stalled handler aborts subsequent writes.
class DeadlineCheckFn : public CefV8Handler {
 public:
  explicit DeadlineCheckFn(uint64_t deadline_ns) : deadline_ns_(deadline_ns) {}
  bool Execute(const CefString& name,
               CefRefPtr<CefV8Value> object,
               const CefV8ValueList& arguments,
               CefRefPtr<CefV8Value>& retval,
               CefString& exception) override {
    const bool ok = (deadline_ns_ == 0) || (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <= deadline_ns_);
    retval = CefV8Value::CreateBool(ok);
    return true;
  }

 private:
  uint64_t deadline_ns_;
  IMPLEMENT_REFCOUNTING(DeadlineCheckFn);
};

// Native functions backing the public page bridges.
class Bridge : public CefV8Handler {
 public:
  Bridge() = default;
  explicit Bridge(std::string security_origin) : security_origin_(std::move(security_origin)) {}
  void SetSecurityOrigin(std::string security_origin) { security_origin_ = std::move(security_origin); }
  bool Execute(const CefString& name,
               CefRefPtr<CefV8Value> object,
               const CefV8ValueList& arguments,
               CefRefPtr<CefV8Value>& retval,
               CefString& exception) override {
    CefRefPtr<CefV8Context> ctx = CefV8Context::GetCurrentContext();
    CefRefPtr<CefFrame> frame = ctx ? ctx->GetFrame() : nullptr;
    retval = CefV8Value::CreateUndefined();
    if (!frame) {
      return true;
    }
    auto str = [&](size_t i, size_t max_len = 0) -> std::string {
      if (arguments.size() <= i || !arguments[i]) {
        return std::string();
      }
      CefRefPtr<CefV8Value> v = arguments[i];
      if (v->IsString()) {
        CefString raw = v->GetStringValue();
        if (max_len > 0 && raw.length() > max_len) {
          return std::string();
        }
        return raw.ToString();
      }
      if (v->IsUndefined() || v->IsNull()) {
        return std::string();
      }
      if (v->IsBool()) {
        return v->GetBoolValue() ? "true" : "false";
      }
      // Objects / numbers: JSON.stringify in the page context.
      CefRefPtr<CefV8Value> json = ctx->GetGlobal()->GetValue("JSON");
      CefRefPtr<CefV8Value> stringify = json ? json->GetValue("stringify") : nullptr;
      if (stringify && stringify->IsFunction()) {
        CefRefPtr<CefV8Value> r = stringify->ExecuteFunction(json, {v});
        if (r && r->IsString()) {
          CefString raw = r->GetStringValue();
          if (max_len > 0 && raw.length() > max_len) {
            return std::string();
          }
          return raw.ToString();
        }
      }
      return std::string();
    };
    const std::string n = name.ToString();
    if (n == "postMessage") {
      if (arguments.empty() || !arguments[0] || !arguments[0]->IsString()) {
        return true;
      }
      const std::string msg_name = str(0, 128);
      if (msg_name.empty()) {
        return true;
      }
      // Password and autofill channels are restricted to the private native reporter handed directly to the installed
      // field scripts; drop page-authored reports before reading or serializing arguments[1].
      if (msg_name == "dew.passwords" || msg_name == "dew.autofill") {
        return true;
      }
      const std::string msg_body = str(1);
      CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgScript);
      CefRefPtr<CefListValue> args = msg->GetArgumentList();
      args->SetString(0, msg_name);
      args->SetString(1, msg_body);
      args->SetString(2, security_origin_);
      frame->SendProcessMessage(PID_BROWSER, msg);
    } else if (n == "media") {
      std::string bits = str(0);
      CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgMedia);
      msg->GetArgumentList()->SetBool(0, bits.size() > 0 && bits[0] == '1');
      msg->GetArgumentList()->SetBool(1, bits.size() > 1 && bits[1] == '1');
      msg->GetArgumentList()->SetBool(2, bits.size() > 2 && bits[2] == '1');
      msg->GetArgumentList()->SetBool(3, bits.size() > 3 && bits[3] == '1');
      msg->GetArgumentList()->SetString(4, str(1));  // the frame's media session, "" for none (kMediaObserver)
      const std::string error = str(2);                // a media or key system error, for the engine's log
      const std::string drm = str(3);                  // protected playback's failure (JSON) for WebKit routing
      if (!error.empty() || !drm.empty()) {
        msg->GetArgumentList()->SetString(5, error);
      }
      if (!drm.empty()) {
        msg->GetArgumentList()->SetString(6, drm);
      }
      msg->GetArgumentList()->SetBool(7, bits.size() > 4 && bits[4] == '1');  // any playing <video> (incl. disablePiP)
      frame->SendProcessMessage(PID_BROWSER, msg);
    } else if (n == "colors") {
      CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgColors);
      msg->GetArgumentList()->SetString(0, str(0));
      msg->GetArgumentList()->SetString(1, str(1));
      msg->GetArgumentList()->SetString(2, str(2));
      msg->GetArgumentList()->SetString(3, str(3));
      for (size_t i = 4; i < 14; ++i) {  // … kind, key under the top bar, background is the page's own, color there, canvas, document
        msg->GetArgumentList()->SetString(i, str(i));
      }
      frame->SendProcessMessage(PID_BROWSER, msg);
    }
    return true;
  }

 private:
  std::string security_origin_;
  IMPLEMENT_REFCOUNTING(Bridge);
};

// Unified per-frame document-start bootstrap: installs whichever lightweight observers and lazy keepers apply to this
// frame in a single V8 compilation and a single native callback (replacing 5 separate context->Eval calls + multiple
// C++ V8 handler allocations). Compiled without a script name ("") so a beforeprint handler's stack through
// window.print shows "<anonymous>" frames, never a Dew address (SelfTestSuites print-stand-in-shape).
//
// Flags bitmask:
//   1   : edit observer (normal web frame — capture input listener, no MutationObserver)
//   2   : edit observer (about:blank / srcdoc frame of web page — re-attaches after document.open()/write())
//   4   : print hold (window.print Proxy holding hidden pages until shown)
//   8   : media keeper (arms full kMediaObserver synchronously on first media activity)
//   16  : main-frame DOMContentLoaded content observer
//   32  : fields keeper (arms held field detector + login/autofill scripts on first field activity)
//   64  : fields keeper exposes __dewPasswords stub
//   128 : fields keeper exposes __dewAutofill stub
//   256 : color observer deferred until post-DCL first paint (arms full kColorObserver)
//
// Native ops via `call(op, arg0)`:
//   0: edited()
//   1: dewShown() -> null | bool
//   2: onShown(fn | null)
//   3: armMedia(triggerEl | null) -> onLateEl | null
//   4: contentLoaded()
//   5: armFields() -> bool
//   6: armColor()
constexpr int kBootEditNormal = 1 << 0;
constexpr int kBootEditBlank = 1 << 1;
constexpr int kBootPrintHold = 1 << 2;
constexpr int kBootMediaKeeper = 1 << 3;
constexpr int kBootContentObserver = 1 << 4;
constexpr int kBootFieldsKeeper = 1 << 5;
constexpr int kBootFieldsHasPw = 1 << 6;
constexpr int kBootFieldsHasAf = 1 << 7;
constexpr int kBootColorDefer = 1 << 8;

const char kFrameBootstrap[] = R"JS((function (flags, call) {
  const win = window, doc = document, apply = Reflect.apply;
  const add = EventTarget.prototype.addEventListener, remove = EventTarget.prototype.removeEventListener;
  const def = Object.defineProperty, desc = Object.getOwnPropertyDescriptor;

  if (flags & 3) {
    try {
      if (flags & 1) {
        let done = false;
        const onInput = e => {
          if (done || !e.isTrusted) return;
          done = true;
          apply(remove, doc, ['input', onInput, true]);
          call(0);
        };
        apply(add, doc, ['input', onInput, true]);
      } else if (flags & 2) {
        let done = false;
        const onInput = e => {
          if (done || !e.isTrusted) return;
          done = true;
          apply(remove, doc, ['input', onInput, true]);
          watch.disconnect();
          call(0);
        };
        const listen = () => { if (!done) apply(add, doc, ['input', onInput, true]); };
        const watch = new MutationObserver(listen);
        watch.observe(doc, { childList: true });
        listen();
      }
    } catch (e) {}
  }

  if (flags & 4) {
    try {
      const original = win.print, later = win.setTimeout;
      const stateDesc = desc(Document.prototype, 'visibilityState');
      const state = stateDesc && stateDesc.get;
      if (typeof original === 'function' && typeof state === 'function') {
        const visible = () => {
          const shown = call(1);
          return shown === null ? apply(state, doc, []) === 'visible' : shown;
        };
        let held = false;
        const stop = () => {
          held = false;
          call(2, null);
          apply(remove, win, ['visibilitychange', onVisible, true]);
          apply(remove, win, ['pagehide', stop, true]);
        };
        // The held print goes ahead in a task of its own, as the page's own call would: never inside the helper's
        // message handler ("dew.shown"), where print's wait on the preview aborted the renderer (no V8 handle scope).
        const onVisible = () => {
          if (held && visible()) {
            stop();
            apply(later, win, [() => apply(original, win, []), 0]);
          }
        };
        const print = new Proxy(original, {
          apply(target, self, args) {
            if (self !== undefined && self !== null && self !== win) return apply(target, self, args);
            if (visible()) return apply(target, win, []);
            if (!held) {
              held = true;
              call(2, onVisible);
              apply(add, win, ['visibilitychange', onVisible, true]);
              apply(add, win, ['pagehide', stop, true]);
            }
            return undefined;
          },
        });
        def(win, 'print', { value: print, writable: true, enumerable: true, configurable: true });
      }
    } catch (e) {}
  }

  if (flags & 8) {
    try {
      const immediateEvents = ['play', 'playing', 'encrypted', 'enterpictureinpicture', 'error'];
      const deferredEvents = ['loadedmetadata'];
      const later = win.setTimeout, clearLater = win.clearTimeout;
      let armed = false, onArmedMedia = null;
      let pendingEl = null, deferredTimer = 0, deferredLoadWired = false, deferredVisWired = false;
      let origConnect = null, keeperConnect = null;
      let origCreateSession = null, keeperCreateSession = null;
      let origMediaSessionDesc = null, keeperMediaSessionGet = null;
      const cleanupDeferred = () => {
        if (deferredTimer) { try { apply(clearLater, win, [deferredTimer]); } catch (e) {} deferredTimer = 0; }
        if (deferredLoadWired) {
          deferredLoadWired = false;
          try { apply(remove, win, ['load', onDeferredLoad, false]); } catch (e) {}
        }
        if (deferredVisWired) {
          deferredVisWired = false;
          try { apply(remove, doc, ['visibilitychange', onDeferredVisible, true]); } catch (e) {}
        }
        pendingEl = null;
      };
      let nativeMediaHook = false, restoreFallbackPlay = null;
      let connectHandOn = false, createSessionHandOn = false, inConnect = false, inCreateSession = false;
      let connectTo = null, createSessionTo = null;
      const restore = () => {
        cleanupDeferred();
        for (const t of immediateEvents) { try { apply(remove, doc, [t, onImmediateMedia, true]); } catch (e) {} }
        for (const t of deferredEvents) { try { apply(remove, doc, [t, onDeferredMedia, true]); } catch (e) {} }
        if (restoreFallbackPlay) { try { restoreFallbackPlay(); } catch (e) {} restoreFallbackPlay = null; }
        try {
          const an = win.AudioNode && win.AudioNode.prototype;
          if (an && origConnect && an.connect === keeperConnect) {
            def(an, 'connect', { configurable: true, writable: true, value: origConnect });
            connectHandOn = true;
          }
        } catch (e) {}
        try {
          const mk = win.MediaKeys && win.MediaKeys.prototype;
          if (mk && origCreateSession && mk.createSession === keeperCreateSession) {
            def(mk, 'createSession', { configurable: true, writable: true, value: origCreateSession });
            createSessionHandOn = true;
          }
        } catch (e) {}
        try {
          const np = win.Navigator && win.Navigator.prototype;
          const cur = np ? desc(np, 'mediaSession') : null;
          if (np && origMediaSessionDesc && cur && cur.get === keeperMediaSessionGet) {
            def(np, 'mediaSession', origMediaSessionDesc);
          }
        } catch (e) {}
      };
      const arm = triggerEl => {
        if (armed) return;
        armed = true;
        restore();
        try {
          const cb = call(3, triggerEl || null, nativeMediaHook);
          if (typeof cb === 'function') onArmedMedia = cb;
        } catch (e) {}
        // What the full observer put over the originals, taken now: a keeper kept by the page hands on to it, not to
        // whatever the page puts on the prototype later.
        try {
          const f = connectHandOn && win.AudioNode && win.AudioNode.prototype.connect;
          if (typeof f === 'function' && f !== origConnect && f !== keeperConnect) connectTo = f;
        } catch (e) {}
        try {
          const f = createSessionHandOn && win.MediaKeys && win.MediaKeys.prototype.createSession;
          if (typeof f === 'function' && f !== origCreateSession && f !== keeperCreateSession) createSessionTo = f;
        } catch (e) {}
      };
      const wireDeferredVisibility = () => {
        if (deferredVisWired) return;
        deferredVisWired = true;
        try { apply(add, doc, ['visibilitychange', onDeferredVisible, true]); } catch (err) {}
      };
      const flushDeferred = () => {
        if (armed) return;
        const el = pendingEl;
        if (doc.hidden) {
          if (deferredTimer) { try { apply(clearLater, win, [deferredTimer]); } catch (e) {} deferredTimer = 0; }
          if (deferredLoadWired) {
            deferredLoadWired = false;
            try { apply(remove, win, ['load', onDeferredLoad, false]); } catch (e) {}
          }
          if (el) wireDeferredVisibility();
          return;
        }
        cleanupDeferred();
        if (el) arm(el);
      };
      const onDeferredLoad = () => {
        deferredLoadWired = false;
        if (!armed && pendingEl) { try { apply(later, win, [flushDeferred, 0]); } catch (e) {} }
      };
      const onDeferredVisible = () => {
        if (armed || doc.hidden) return;
        deferredVisWired = false;
        try { apply(remove, doc, ['visibilitychange', onDeferredVisible, true]); } catch (e) {}
        if (!pendingEl) return;
        if (doc.readyState === 'complete') { flushDeferred(); return; }
        if (!deferredLoadWired) {
          deferredLoadWired = true;
          try { apply(add, win, ['load', onDeferredLoad, { once: true }]); } catch (err) {}
        }
        if (!deferredTimer) {
          try { deferredTimer = apply(later, win, [flushDeferred, 3500]); } catch (err) {}
        }
      };
      const notifyExtra = el => {
        if (!el || typeof el.pause !== 'function' || (el.nodeName !== 'AUDIO' && el.nodeName !== 'VIDEO')) return;
        if (!armed) arm(el);
        else if (onArmedMedia) { try { onArmedMedia(el); } catch (e) {} }
      };
      const onImmediateMedia = e => {
        if (armed) return;
        const t = e && e.target;
        const tn = t && t.nodeName;
        if ((tn === 'VIDEO' || tn === 'AUDIO') && t instanceof HTMLMediaElement) arm(t);
      };
      const onDeferredMedia = e => {
        if (armed) return;
        const t = e && e.target;
        const tn = t && t.nodeName;
        if ((tn !== 'VIDEO' && tn !== 'AUDIO') || !(t instanceof HTMLMediaElement)) return;
        if (doc.hidden) {
          pendingEl = t;
          wireDeferredVisibility();
          return;
        }
        if (doc.readyState === 'complete') { arm(t); return; }
        pendingEl = t;
        if (!deferredLoadWired) {
          deferredLoadWired = true;
          try { apply(add, win, ['load', onDeferredLoad, { once: true }]); } catch (err) {}
        }
        if (!deferredTimer) {
          try { deferredTimer = apply(later, win, [flushDeferred, 3500]); } catch (err) {}
        }
      };
      for (const t of immediateEvents) apply(add, doc, [t, onImmediateMedia, true]);
      for (const t of deferredEvents) apply(add, doc, [t, onDeferredMedia, true]);
      // Patch 0045: register `notifyExtra` directly into a hidden `v8::Private` on this context's global so Blink's
      // HTMLMediaElement::SetPaused(false) notifies Dew of shadow-root and detached media plays without wrapping
      // `Element.prototype.attachShadow`, `window.Audio`, or `HTMLMediaElement.prototype.play`.
      try {
        def(win, '__dewMediaHook', { configurable: true, writable: true, enumerable: false, value: notifyExtra });
        nativeMediaHook = !!call(7);
        delete win.__dewMediaHook;
      } catch (e) { try { delete win.__dewMediaHook; } catch (e2) {} }
      if (!nativeMediaHook) {
        try {
          const rf = call(8, notifyExtra, arm);
          if (typeof rf === 'function') restoreFallbackPlay = rf;
        } catch (e) {}
      }
      // A keeper hands a call on to the full observer's wrapper taken when arming put the original back, and never
      // back into itself. When the page had wrapped the keeper instead (its wrapper calls the keeper as its original,
      // and the observer then wraps the page's wrapper), the keeper calls the original directly, so the page's wrapper
      // runs once per call.
      try {
        const an = win.AudioNode && win.AudioNode.prototype;
        if (an && typeof an.connect === 'function') {
          origConnect = an.connect;
          keeperConnect = new Proxy(origConnect, {
            apply(target, self, args) {
              arm(null);
              const fn = connectTo;
              if (!fn || inConnect) return apply(target, self, args);
              inConnect = true;
              try { return apply(fn, self, args); } finally { inConnect = false; }
            }
          });
          def(an, 'connect', { configurable: true, writable: true, value: keeperConnect });
        }
      } catch (e) {}
      try {
        const mk = win.MediaKeys && win.MediaKeys.prototype;
        if (mk && typeof mk.createSession === 'function') {
          origCreateSession = mk.createSession;
          keeperCreateSession = new Proxy(origCreateSession, {
            apply(target, self, args) {
              arm(null);
              const fn = createSessionTo;
              if (!fn || inCreateSession) return apply(target, self, args);
              inCreateSession = true;
              try { return apply(fn, self, args); } finally { inCreateSession = false; }
            }
          });
          def(mk, 'createSession', { configurable: true, writable: true, value: keeperCreateSession });
        }
      } catch (e) {}
      try {
        const np = win.Navigator && win.Navigator.prototype;
        const d = np ? desc(np, 'mediaSession') : null;
        if (d && d.get && d.configurable) {
          origMediaSessionDesc = d;
          keeperMediaSessionGet = new Proxy(d.get, {
            apply(target, self, args) {
              arm(null);
              return apply(target, self, args);
            }
          });
          def(np, 'mediaSession', {
            configurable: true,
            enumerable: d.enumerable,
            get: keeperMediaSessionGet
          });
        }
      } catch (e) {}
      // The helper arms through this when the protected playback watch reaches the document after it started
      // ("dew.drmwatch": every page the engine didn't make, e.g. an extension's chrome.tabs.create, and live pages when
      // the watch is turned on): the keeper's functions go back before the full observer wraps them.
      try { call(9, () => arm(null)); } catch (e) {}
    } catch (e) {}
  }

  if (flags & 32) {
    try {
      const hasPw = !!(flags & 64), hasAf = !!(flags & 128);
      const getAttr = Element.prototype.getAttribute;
      const callFn = Function.prototype.call.bind(Function.prototype.call);
      let inputTypeLookedUp = false, getInputType = null;
      let formElLookedUp = false, getFormElements = null;
      const formElements = form => {
        if (!form) return null;
        if (!formElLookedUp) {
          formElLookedUp = true;
          const d = win.HTMLFormElement && desc(win.HTMLFormElement.prototype, 'elements');
          getFormElements = d && d.get;
        }
        try { return getFormElements ? callFn(getFormElements, form) : form.elements; } catch (e) { return null; }
      };
      const NOT_FIELDS = { hidden: 1, submit: 1, button: 1, image: 1, reset: 1, checkbox: 1, radio: 1, file: 1, range: 1,
                           color: 1, date: 1, 'datetime-local': 1, time: 1, week: 1 };
      const HINT_LONG_RE = /user|login|sign.?in|account|handle|member|otp|auth|email|e-mail|pass|card|cc-|cvv|cvc|cvn|security|company|addr|street|suite|locality|region|postal|postcode|zipcode|phone|telephone|telefon|country|billing|shipping|billto|shipto|firstname|lastname|fullname|givenname|familyname|surname|vorname|nachname|fname|lname|uname|expiry|expir|expdate|expmonth|expyear|organization|organisation|identif|mailbox/i;
      // Short ambiguous tokens require a word/separator, ALL-CAPS, or camelCase boundary so words like "opacity",
      // "caption", "thumbnail", "example", "expand", "statement", "organize", or "filename" do not trigger a 102 KB compile.
      const HINT_SHORT_RE = /(?:^|[^a-z])(?:Exp|Org|City|Apt|Mail|State|Ident|Tel|Zip|Post|Name|Bill|Ship|EXP|ORG|CITY|APT|MAIL|STATE|IDENT|TEL|ZIP|POST|NAME|BILL|SHIP)(?:$|[^a-z])|(?:^|[^a-zA-Z])(?:exp|org|city|apt|mail|state|ident|tel|zip|post|name|bill|ship)(?:$|[^a-zA-Z])/;
      const matchesHint = s => HINT_LONG_RE.test(s) || HINT_SHORT_RE.test(s);
      const later = win.setTimeout, clearLater = win.clearTimeout;
      let armed = false, arming = false, pendingEngineWakes = 0, engineLoadWired = false, engineVisWired = false, engineTimer = 0, resetGen = 0;
      let lastFrameInputAt = 0, lastMissEl = null, lastMissType = '', lastMissAt = 0;
      const cleanupEngineDefer = () => {
        if (engineTimer) { try { apply(clearLater, win, [engineTimer]); } catch (e) {} engineTimer = 0; }
        if (engineLoadWired) {
          engineLoadWired = false;
          try { apply(remove, win, ['load', onEngineLoad, false]); } catch (e) {}
        }
        if (engineVisWired) {
          engineVisWired = false;
          try { apply(remove, doc, ['visibilitychange', onEngineVisible, true]); } catch (e) {}
        }
      };
      const removeBootstrapListeners = () => {
        try { apply(remove, win, ['focusin', onFocusIn, true]); } catch (e) {}
        try { apply(remove, win, ['pointerdown', onPointerDown, true]); } catch (e) {}
        try { apply(remove, win, ['pointerup', onFrameUserInput, true]); } catch (e) {}
        try { apply(remove, win, ['keydown', onFrameUserInput, true]); } catch (e) {}
        try { apply(remove, win, ['submit', onSubmit, true]); } catch (e) {}
        try { apply(remove, win, ['message', onMessage, true]); } catch (e) {}
      };
      let armFailures = 0;
      const arm = reason => {
        if (armed) return true;
        if (arming || armFailures >= 3) return false;
        arming = true;
        lastMissEl = null;
        cleanupEngineDefer();
        removeBootstrapListeners();
        if (win.__dewFields === fs) { try { delete win.__dewFields; } catch (e) {} }
        if (hasPw && win.__dewPasswords === ps) { try { delete win.__dewPasswords; } catch (e) {} }
        if (hasAf && win.__dewAutofill === af) { try { delete win.__dewAutofill; } catch (e) {} }
        const wakes = pendingEngineWakes;
        pendingEngineWakes = 0;
        try { def(win, '__dewFieldsLateReason', { value: reason || '', configurable: true, enumerable: false, writable: true }); } catch (e) {}
        try { def(win, '__dewFieldsPendingWakes', { value: wakes, configurable: true, enumerable: false, writable: true }); } catch (e) {}
        let ok = false;
        try { ok = call(5, reason || '') === true; } catch (e) {}
        try { delete win.__dewFieldsLateReason; } catch (e) {}
        try { delete win.__dewFieldsPendingWakes; } catch (e) {}
        arming = false;
        if (ok) {
          armed = true;
          return true;
        }
        armFailures++;
        if (armFailures >= 3) {
          armed = true;
          return false;
        }
        if (!win.__dewFields) { try { def(win, '__dewFields', { value: fs, writable: false, enumerable: false, configurable: true }); } catch (e) {} }
        if (hasPw && ps && !win.__dewPasswords) { try { def(win, '__dewPasswords', { value: ps, writable: false, enumerable: false, configurable: true }); } catch (e) {} }
        if (hasAf && af && !win.__dewAutofill) { try { def(win, '__dewAutofill', { value: af, writable: false, enumerable: false, configurable: true }); } catch (e) {} }
        bindBootstrapListeners();
        return false;
      };
      const flushEngineWake = gen => {
        if (armed || gen !== resetGen) return;
        engineTimer = 0;
        if (doc.hidden) {
          cleanupEngineDefer();
          if (!engineVisWired) {
            engineVisWired = true;
            try { apply(add, doc, ['visibilitychange', onEngineVisible, true]); } catch (e) {}
          }
          return;
        }
        arm('engine');
      };
      const onEngineLoad = () => {
        engineLoadWired = false;
        if (!armed && pendingEngineWakes > 0) {
          if (engineTimer) { try { apply(clearLater, win, [engineTimer]); } catch (e) {} engineTimer = 0; }
          const gen = resetGen;
          try { engineTimer = apply(later, win, [() => flushEngineWake(gen), 0]); } catch (e) {}
        }
      };
      const onEngineVisible = () => {
        if (armed || doc.hidden) return;
        if (engineVisWired) {
          engineVisWired = false;
          try { apply(remove, doc, ['visibilitychange', onEngineVisible, true]); } catch (e) {}
        }
        scheduleEngineWake();
      };
      const scheduleEngineWake = () => {
        if (armed) return;
        if (doc.hidden) {
          if (!engineVisWired) {
            engineVisWired = true;
            try { apply(add, doc, ['visibilitychange', onEngineVisible, true]); } catch (e) {}
          }
          return;
        }
        if (doc.readyState === 'complete') {
          arm('engine');
          return;
        }
        if (!engineLoadWired) {
          engineLoadWired = true;
          try { apply(add, win, ['load', onEngineLoad, { once: true }]); } catch (e) {}
        }
        if (!engineTimer) {
          const gen = resetGen;
          try { engineTimer = apply(later, win, [() => flushEngineWake(gen), 3500]); } catch (e) {}
        }
      };
      const eventTarget = e => {
        const t = e.target;
        return (t && t.shadowRoot && e.composedPath) ? (e.composedPath()[0] || t) : t;
      };
      const inputTypeOf = el => {
        if (!inputTypeLookedUp) {
          inputTypeLookedUp = true;
          const d = win.HTMLInputElement && desc(win.HTMLInputElement.prototype, 'type');
          getInputType = d && d.get;
        }
        if (!getInputType) return String(callFn(getAttr, el, 'type') || '').toLowerCase();
        try { return callFn(getInputType, el); } catch (e) { return null; }
      };
      const formHasPassword = form => {
        const els = formElements(form);
        if (!els || els.length <= 1) return false;
        for (let i = 0; i < els.length; i++) {
          const c = els[i];
          if (c && c.tagName === 'INPUT' && inputTypeOf(c) === 'password') return true;
        }
        return false;
      };
      const shouldArmTarget = (el, trusted) => {
        if (!el || el.nodeType !== 1) return false;
        const tag = el.tagName;
        if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') return false;
        let type = '';
        if (tag === 'INPUT') {
          type = inputTypeOf(el);
          if (type === null || NOT_FIELDS[type] === 1) return false;
          if (type === 'password') return true;
          if (type === 'search') {
            const ac = String(callFn(getAttr, el, 'autocomplete') || '').trim().toLowerCase();
            return ac !== '' && ac !== 'on' && ac !== 'off';
          }
        }
        if (trusted) return true;
        if (type === 'email' || type === 'tel') return true;
        const form = el.form;
        if (!form && el === lastMissEl && type === lastMissType && el.isConnected &&
            (Date.now() - lastMissAt) < 500 && !callFn(getAttr, el, 'autocomplete')) return false;
        if (form && formHasPassword(form)) return true;
        const ac = String(callFn(getAttr, el, 'autocomplete') || '').trim().toLowerCase();
        if (ac !== '' && ac !== 'on' && ac !== 'off') return true;
        let v;
        if ((v = callFn(getAttr, el, 'name')) && matchesHint(v)) return true;
        if ((v = el.id) && matchesHint(v)) return true;
        if ((v = callFn(getAttr, el, 'aria-label')) && matchesHint(v)) return true;
        if ((v = callFn(getAttr, el, 'placeholder')) && matchesHint(v)) return true;
        // Avoid touching `el.labels`: Blink allocates a live kTreeScope LabelsNodeList on Document that triggers
        // Document::InvalidateNodeListCaches on every subsequent DOM insert/remove in the frame. Check enclosing
        // <label> and (only when `el.id` is non-empty) static `label[for=...]` instead.
        try {
          const enc = typeof el.closest === 'function' ? el.closest('label') : null;
          if (enc && matchesHint(enc.textContent || '')) return true;
          const eid = el.id;
          if (eid) {
            const root = typeof el.getRootNode === 'function' ? el.getRootNode() : doc;
            const qs = root && typeof root.querySelector === 'function' ? root : doc;
            const esc = win.CSS && typeof win.CSS.escape === 'function'
              ? win.CSS.escape(eid)
              : eid.replace(/["\\\n\r\f]/g, m => '\\' + m.charCodeAt(0).toString(16) + ' ');
            const lbl = qs.querySelector('label[for="' + esc + '"]');
            if (lbl && matchesHint(lbl.textContent || '')) return true;
          }
        } catch (e) {}
        if (!form && el.isConnected) { lastMissEl = el; lastMissType = type; lastMissAt = Date.now(); }
        return false;
      };
      const formMayHaveFields = form => {
        const els = formElements(form);
        if (!els) return true;
        for (let i = 0; i < els.length; i++) {
          if (shouldArmTarget(els[i], false)) return true;
        }
        return false;
      };
      // Programmatic `el.focus()` dispatches a UA-trusted `focusin` event (`e.isTrusted === true`). Using
      // `navigator.userActivation.isActive` leaks a parent-frame click ("Start Test" in Speedometer) into child
      // iframes for 5 s, compiling 102 KB on `.new-todo.focus()`. Gate trusted focus bypass on a trusted keydown,
      // pointerdown, or pointerup inside THIS frame within 1 s (covers Tab navigation, slow clicks, and
      // `<label>` clicks while ignoring script-driven focus loops inside benchmark sub-iframes).
      const onFrameUserInput = e => { if (!armed && e && e.isTrusted) lastFrameInputAt = Date.now(); };
      const onFocusIn = e => {
        if (!armed && shouldArmTarget(eventTarget(e), !!(e && e.isTrusted && (Date.now() - lastFrameInputAt) < 1000))) arm('focusin');
      };
      const onPointerDown = e => {
        if (armed || !e || !e.isTrusted) return;
        lastFrameInputAt = Date.now();
        if (shouldArmTarget(eventTarget(e), true)) arm('pointerdown');
      };
      const onSubmit = e => { if (!armed && (!e || e.isTrusted || formMayHaveFields(e.target))) arm('submit'); };
      let replayingMsg = false;
      const onMessage = e => {
        if (armed || replayingMsg) return;
        const d = e.data;
        if (d && typeof d === 'object' && (d.__dewPwOffset || d.__dewAfOffset)) {
          const ok = arm('message');
          const needPw = !!(d.__dewPwOffset && hasPw && win.__dewPasswords && win.__dewPasswords !== ps);
          const needAf = !!(d.__dewAfOffset && hasAf && win.__dewAutofill && win.__dewAutofill !== af);
          // Listeners added to `window` during arm('message') are skipped for this in-flight AT_TARGET event;
          // re-dispatch once only when the target handler actually installed, guarded against recursive re-entry.
          if (ok || needPw || needAf) {
            replayingMsg = true;
            try { win.dispatchEvent(new MessageEvent('message', { data: d, origin: e.origin, source: e.source })); }
            catch (err) {}
            finally { replayingMsg = false; }
          }
        }
      };
      const bindBootstrapListeners = () => {
        apply(add, win, ['focusin', onFocusIn, true]);
        apply(add, win, ['pointerdown', onPointerDown, true]);
        apply(add, win, ['pointerup', onFrameUserInput, true]);
        apply(add, win, ['keydown', onFrameUserInput, true]);
        apply(add, win, ['submit', onSubmit, true]);
        apply(add, win, ['message', onMessage, true]);
      };
      const fsWake = () => {
        pendingEngineWakes++;
        scheduleEngineWake();
      };
      const fsRebind = () => {
        if (armed) return;
        resetGen++;
        cleanupEngineDefer();
        pendingEngineWakes = 0;
        lastFrameInputAt = 0;
        lastMissEl = null;
        lastMissType = '';
        lastMissAt = 0;
        bindBootstrapListeners();
      };
      const fs = Object.freeze({
        version: 1,
        native: true,
        ENGINE: 'engine',
        stats: () => ({ native: true, engineWakes: pendingEngineWakes, built: false, observing: false }),
        engineWake: fsWake,
        field: el => { arm('api'); return win.__dewFields && win.__dewFields !== fs ? win.__dewFields.field(el) : null; },
        formFields: el => { arm('api'); return win.__dewFields && win.__dewFields !== fs ? win.__dewFields.formFields(el) : []; },
        classify: root => { arm('api'); return win.__dewFields && win.__dewFields !== fs ? win.__dewFields.classify(root) : []; },
        watch: sub => { arm('api'); return win.__dewFields && win.__dewFields !== fs ? win.__dewFields.watch(sub) : { wake: () => {} }; }
      });
      try { def(win, '__dewFields', { value: fs, writable: false, enumerable: false, configurable: true }); } catch (e) {}
      try { call(10, fsRebind, fsWake, arm); } catch (e) {}
      // `arm` evaluates the real scripts synchronously (`call(5)`), so the stand-ins hand the call on and give back its
      // answer: Dew Agent's sign-in reads what the fill did from it (`PasswordsController.agentFill`).
      let ps = null, af = null;
      if (hasPw) {
        ps = Object.freeze({
          dispatch: p => { arm('dispatch'); return win.__dewPasswords && win.__dewPasswords !== ps ? win.__dewPasswords.dispatch(p) : undefined; },
          agentStream: () => { arm('dispatch'); return win.__dewPasswords && win.__dewPasswords !== ps ? win.__dewPasswords.agentStream() : null; }
        });
        try { def(win, '__dewPasswords', { value: ps, writable: false, enumerable: false, configurable: true }); } catch (e) {}
      }
      if (hasAf) {
        af = Object.freeze({
          dispatch: p => { arm('dispatch'); return win.__dewAutofill && win.__dewAutofill !== af ? win.__dewAutofill.dispatch(p) : undefined; }
        });
        try { def(win, '__dewAutofill', { value: af, writable: false, enumerable: false, configurable: true }); } catch (e) {}
      }
      bindBootstrapListeners();
    } catch (e) {}
  }
}))JS";

// Fallback on engines without patch 0045: evaluated only when `call(7)` returns false so modern frames never parse or
// compile these ~2 KB of attachShadow/Audio/play Proxy wrappers.
const char kMediaHookFallback[] = R"JS((function (notifyExtra, arm) {
  const win = window, apply = Reflect.apply, def = Object.defineProperty;
  const add = EventTarget.prototype.addEventListener, remove = EventTarget.prototype.removeEventListener;
  const onShadowPlay = e => { if (e && e.target instanceof HTMLMediaElement) notifyExtra(e.target); };
  let origPlay = null, keeperPlay = null;
  try {
    const ep = win.Element && win.Element.prototype;
    if (ep && typeof ep.attachShadow === 'function') {
      const origAttachShadow = ep.attachShadow;
      const callFn = Function.prototype.call.bind(Function.prototype.call);
      const wrappedAttachShadow = ({
        attachShadow(init) {
          const sr = arguments.length ? callFn(origAttachShadow, this, init) : callFn(origAttachShadow, this);
          try { if (sr) callFn(add, sr, 'play', onShadowPlay, true); } catch (e) {}
          return sr;
        }
      }).attachShadow;
      def(ep, 'attachShadow', { configurable: true, writable: true, value: wrappedAttachShadow });
    }
  } catch (e) {}
  try {
    const OrigAudio = win.Audio;
    if (typeof OrigAudio === 'function') {
      def(win, 'Audio', { configurable: true, writable: true, value: new Proxy(OrigAudio, {
        construct(target, args, newTarget) {
          const el = Reflect.construct(target, args, newTarget);
          try {
            const onDetachedPlay = () => {
              try { apply(remove, el, ['play', onDetachedPlay, true]); } catch (e) {}
              notifyExtra(el);
            };
            apply(add, el, ['play', onDetachedPlay, true]);
          } catch (e) {}
          return el;
        }
      }) });
    }
  } catch (e) {}
  try {
    const proto = win.HTMLMediaElement && win.HTMLMediaElement.prototype;
    if (proto && typeof proto.play === 'function') {
      origPlay = proto.play;
      keeperPlay = new Proxy(origPlay, {
        apply(target, self, args) {
          arm(null);
          const fn = win.HTMLMediaElement && win.HTMLMediaElement.prototype.play;
          return apply(typeof fn === 'function' && fn !== origPlay && fn !== keeperPlay ? fn : target, self, args);
        }
      });
      def(proto, 'play', { configurable: true, writable: true, value: keeperPlay });
    }
  } catch (e) {}
  return () => {
    try {
      const proto = win.HTMLMediaElement && win.HTMLMediaElement.prototype;
      if (proto && origPlay && proto.play === keeperPlay) {
        def(proto, 'play', { configurable: true, writable: true, value: origPlay });
      }
    } catch (e) {}
  };
}))JS";

// Main-frame-only bootstrap (`kBootContentObserver` + `kBootColorDefer`), evaluated only on main frames so
// ad/embed/widget subframes never parse or compile ~3.4 KB of main-frame-only JS on `OnContextCreated`.
const char kMainFrameBootstrap[] = R"JS((function (flags, call) {
  const win = window, doc = document, apply = Reflect.apply;
  const add = EventTarget.prototype.addEventListener, remove = EventTarget.prototype.removeEventListener;

  if (flags & 16) {
    try {
      if (doc.readyState !== 'loading') {
        call(4);
      } else {
        let done = false;
        apply(add, win, ['DOMContentLoaded', e => {
          if (done || !e.isTrusted) return;
          done = true;
          call(4);
        }, true]);
      }
    } catch (e) {}
  }

  if (flags & 256) {
    try {
      // Defer compiling the ~58 KB kColorObserver (and installing its document-wide MutationObserver + <dew-probe> DOM
      // layout probe) until the document finishes loading (with a 4500 ms post-DCL cap for stalled loads so heavy pages
      // like CNN/Twitch/BBC/Maps never pay compile/forced-layout cost before loadEventEnd/LCP) and only while visible.
      const later = win.setTimeout, clearLater = win.clearTimeout;
      let armed = false, loadWired = false, dclWired = false, visWired = false, fallbackTimer = 0, fallbackExpired = false;
      const cleanup = () => {
        if (fallbackTimer) { try { apply(clearLater, win, [fallbackTimer]); } catch (e) {} fallbackTimer = 0; }
        if (loadWired) { loadWired = false; try { apply(remove, win, ['load', onLoad, false]); } catch (e) {} }
        if (dclWired) { dclWired = false; try { apply(remove, doc, ['DOMContentLoaded', onDCL, true]); } catch (e) {} }
        if (visWired) { visWired = false; try { apply(remove, doc, ['visibilitychange', onVisible, true]); } catch (e) {} }
        try { apply(remove, win, ['pageshow', onPageShow, true]); } catch (e) {}
      };
      const arm = () => {
        if (armed) return;
        if (doc.hidden) { waitVisible(); return; }
        armed = true;
        cleanup();
        call(6);
      };
      const waitVisible = () => {
        if (armed || visWired) return;
        visWired = true;
        try { apply(add, doc, ['visibilitychange', onVisible, true]); } catch (e) {}
      };
      const onVisible = () => {
        if (armed || doc.hidden) return;
        if (visWired) { visWired = false; try { apply(remove, doc, ['visibilitychange', onVisible, true]); } catch (e) {} }
        if (fallbackExpired) { arm(); return; }
        schedule();
      };
      const onLoad = () => {
        loadWired = false;
        if (armed) return;
        if (doc.hidden) { waitVisible(); return; }
        try { apply(later, win, [arm, 0]); } catch (e) {}
      };
      const armFallback = () => {
        if (armed || fallbackTimer || fallbackExpired || doc.hidden) return;
        try {
          fallbackTimer = apply(later, win, [() => {
            fallbackTimer = 0;
            fallbackExpired = true;
            arm();
          }, 4500]);
        } catch (e) {}
      };
      const onDCL = e => {
        if (!e || !e.isTrusted) return;
        if (dclWired) { dclWired = false; try { apply(remove, doc, ['DOMContentLoaded', onDCL, true]); } catch (err) {} }
        armFallback();
      };
      const onPageShow = e => { if (!armed && e && e.persisted) arm(); };
      const schedule = () => {
        if (armed) return;
        if (doc.hidden) { waitVisible(); return; }
        if (doc.readyState === 'complete') {
          try { apply(later, win, [arm, 0]); } catch (e) {}
          return;
        }
        if (!loadWired) {
          loadWired = true;
          try { apply(add, win, ['load', onLoad, { once: true }]); } catch (e) {}
        }
        if (doc.readyState === 'loading') {
          if (!dclWired) {
            dclWired = true;
            try { apply(add, doc, ['DOMContentLoaded', onDCL, true]); } catch (e) {}
          }
        } else {
          armFallback();
        }
      };
      apply(add, win, ['pageshow', onPageShow, true]);
      schedule();
    } catch (e) {}
  }
}))JS";

// Dew shows none of Chromium's own passkey UI: not its autofill dropdown's
// passkey entries ("Use a passkey from another device", saved passkeys), not its "Use your security key" dialog, its
// phone / tablet QR dialog, PIN or account sheets. No pref or feature switch of Chromium 154 / 156 stops them short of
// removing the API (blink's WebAuth: no PublicKeyCredential at all, which password managers' page scripts read), and
// desktop Chrome always reports a security key or phone as possible, so its dropdown offers one whenever a page has a
// conditional request pending. So WebAuthn requests stop in the page, before they reach Chromium: each main world gets,
// before the page's scripts run (at its document's commit, OnLoadStart: see there), stand-ins for
// CredentialsContainer.prototype.get / create and PublicKeyCredential's isConditionalMediationAvailable,
// isUserVerifyingPlatformAuthenticatorAvailable and getClientCapabilities. Each is a Proxy of the original (name,
// length, no prototype, "[native code]", `new` a TypeError), and calls that aren't WebAuthn (no `publicKey`: passwords,
// FedCM, OTP; not an immediate one, below) go to the original unchanged. The API stays, so sites see a browser with no
// passkeys, security keys or phones to offer:
//   - a conditional get (passkey autofill) stays pending until the page aborts it (its signal's reason), as in a browser
//     with nothing to suggest; it never rejects on its own: a password manager's page script races its own answer
//     against the browser's (Bitwarden's Promise.race), and a rejection would end the race before its answer;
//   - a modal get (a "Sign in with a passkey" button, a security key prompt) and a create (also conditional create)
//     reject at once with NotAllowedError, Chromium's own error for a request that ends without a credential, so sites
//     fall back to passwords; an aborted signal rejects with its reason, as Chromium does;
//   - isConditionalMediationAvailable() is false, so sites don't start passkey autofill; true once something in the page
//     has taken over navigator.credentials.get (a password manager's page script, which wraps it on the instance and
//     answers conditional requests itself), so its passkey suggestions still come;
//   - an immediate get (`uiMode: 'immediate'`, new in Chromium 158 and on by default: with `password: true` and no
//     `publicKey` too, it goes to Chromium's authenticator and its sign-in sheet) rejects at once with NotAllowedError,
//     Chromium's own answer when it has nothing to offer at once (a flow of its own, `immediate`: Dew's security key
//     and phone UI lifting `get` doesn't bring Chromium's immediate sheet back);
//   - isUserVerifyingPlatformAuthenticatorAvailable() is false (no platform passkeys: sites don't offer to create one),
//     and getClientCapabilities() says the same (conditionalGet, conditionalCreate, hybridTransport, immediateGet,
//     passkeyPlatformAuthenticator, userVerifyingPlatformAuthenticator false; the rest as Chromium says).
// Every main world, web pages' and the rest (an extension's own pages, a popup's about:blank): a fresh frame a page
// makes to reach an untouched original gets its own stand-ins as its about:blank commits (inside the page's appendChild).
// A password manager's page script (MAIN world, after this) wraps the stand-ins: what it answers itself is unchanged,
// and what it hands back to the browser ends here. Also stopped: Digital Credentials (`navigator.credentials.get /
// create({digital})`: Chromium's phone dialog), rejected with NotAllowedError, as when the person cancels. Not Secure
// Payment Confirmation: with no passkey of Dew's to match it ends with AbortError and no window.
// What a request asks is read once and Blink gets a view of the options that answers the same (a getter that answers
// differently the second time can't slip past). `flows` lets a flow through to Chromium as before, one by one
// (`conditional`, `get`, `create`, `digital`, `immediate`: see kChromiumPasskeyFlows), for system passkeys and
// Dew's own security key and phone UI later. The originals are taken here, so a page changing them later changes
// nothing. Not covered: a page reaching, in the same script, into a window whose document hasn't committed yet (an
// iframe on its way to its src, `window.open` before its first commit), before that script ends: Blink adds the
// interfaces after CEF's OnContextCreated, and the stand-ins come in a microtask there.
const char kPasskeyGate[] = R"JS((function (flows, state) {
  const win = window, later = win.queueMicrotask, timer = win.setTimeout;
  let tries = 0;
  const install = () => {
    if (state(false)) return true;  // this document has them already
    const Creds = win.CredentialsContainer, PKC = win.PublicKeyCredential;
    if (typeof Creds !== 'function' || typeof PKC !== 'function') {
      // A window whose document hasn't committed (an iframe's or a popup's initial empty document) gets the interfaces
      // just after its context is made: again in a microtask (a page script that reached into the window has them
      // once that script ends), then in a task. An insecure context never has them.
      if (tries === 0 && typeof later === 'function') { tries = 1; Reflect.apply(later, win, [install]); }
      else if (tries === 1 && typeof timer === 'function') { tries = 2; Reflect.apply(timer, win, [install, 0]); }
      return false;
    }
    const apply = Reflect.apply, reflectGet = Reflect.get;
    const define = Object.defineProperty, describe = Object.getOwnPropertyDescriptor;
    const P = Promise, then = P.prototype.then, rejected = P.reject, resolved = P.resolve, DE = win.DOMException;
    const add = EventTarget.prototype.addEventListener;
    const aborted = describe(AbortSignal.prototype, 'aborted').get, reason = describe(AbortSignal.prototype, 'reason').get;
    const credsOf = describe(Navigator.prototype, 'credentials').get;
    const notAllowed = () => new DE('The operation either timed out or was not allowed. See: ' +
        'https://www.w3.org/TR/webauthn-2/#sctn-privacy-considerations-client.', 'NotAllowedError');
    const isObject = v => (typeof v === 'object' && v !== null) || typeof v === 'function';
    // What a request asks, read once (a getter can answer differently the next time); Blink is given a view of the
    // options that answers the same (`view`). Reading may throw: the call rejects with it, as Blink's would.
    const read = options => {
      if (!isObject(options)) return { kind: null };
      const publicKey = options.publicKey, digital = options.digital, mediation = options.mediation;
      // uiMode as Blink reads it (an enum: ToString once; a Symbol throws, as in Blink). password is read once and Blink
      // gets that value: a boolean to get, a PasswordCredential's data or form to create (a boolean there is a TypeError).
      let uiMode = options.uiMode;
      if (uiMode !== undefined) uiMode = `${uiMode}`;
      const passwordOption = options.password, password = !!passwordOption;
      const kind = publicKey !== undefined ? 'webauthn' : digital !== undefined ? 'digital'
                 : uiMode === 'immediate' && password ? 'immediate' : null;
      // An immediate sign-in, with a passkey or passwords only: a flow of its own (Chromium's immediate sheet).
      const immediate = uiMode === 'immediate' && (kind === 'webauthn' || kind === 'immediate');
      let signal = null;  // an AbortSignal of any frame (its brand, not instanceof)
      if (kind !== null) {
        const s = options.signal;
        try { if (s !== undefined && s !== null) { apply(aborted, s, []); signal = s; } } catch (e) {}
      }
      return { kind, immediate, publicKey, digital, mediation, uiMode, passwordOption, signal, options };
    };
    const view = (args, r) => {
      if (!isObject(r.options)) return args;
      const pinned = new Proxy(r.options, { get: (target, key, receiver) =>
        key === 'publicKey' ? r.publicKey : key === 'digital' ? r.digital : key === 'mediation' ? r.mediation
          : key === 'uiMode' ? r.uiMode : key === 'password' ? r.passwordOption : reflectGet(target, key, receiver) });
      const out = [pinned];
      for (let i = 1; i < args.length; i++) out[i] = args[i];
      return out;
    };
    const cancelled = signal => signal !== null && apply(aborted, signal, []);
    const refuse = signal => new P((_, reject) => reject(cancelled(signal) ? apply(reason, signal, []) : notAllowed()));
    const hold = signal => new P((_, reject) => {
      if (signal === null) return;
      if (cancelled(signal)) { reject(apply(reason, signal, [])); return; }
      apply(add, signal, ['abort', () => reject(apply(reason, signal, [])), { once: true }]);
    });
    const replace = (target, name, handler) => {
      const d = describe(target, name);
      if (!d || typeof d.value !== 'function') return null;
      const proxy = new Proxy(d.value, { apply: handler });
      define(target, name, { value: proxy, writable: d.writable, enumerable: d.enumerable, configurable: d.configurable });
      return proxy;
    };
    // Whatever `this` is: a CredentialsContainer of another frame is one too, and a wrong one would only be refused by
    // Blink (its TypeError becomes NotAllowedError here).
    const request = (r, flow, original, self, args) => flows[flow] ? apply(original, self, view(args, r)) : refuse(r.signal);
    const get = replace(Creds.prototype, 'get', (original, self, args) => {
      let r;
      try { r = read(args[0]); } catch (e) { return apply(rejected, P, [e]); }
      if (r.kind === 'digital') return request(r, 'digital', original, self, args);
      if (r.immediate) return request(r, 'immediate', original, self, args);
      if (r.kind === 'webauthn' && r.mediation === 'conditional') {
        return flows.conditional ? apply(original, self, view(args, r)) : hold(r.signal);
      }
      if (r.kind === 'webauthn') return request(r, 'get', original, self, args);
      return apply(original, self, view(args, r));
    });
    replace(Creds.prototype, 'create', (original, self, args) => {
      let r;
      try { r = read(args[0]); } catch (e) { return apply(rejected, P, [e]); }
      if (r.kind === 'digital') return request(r, 'digital', original, self, args);
      // A conditional create (a password manager's passkey upgrade) is a conditional flow, not a dialog.
      if (r.kind === 'webauthn') return request(r, r.mediation === 'conditional' ? 'conditional' : 'create', original, self, args);
      return apply(original, self, view(args, r));
    });
    // Something in the page answers conditional requests itself: navigator.credentials.get isn't this stand-in any more.
    const takenOver = () => {
      try { return apply(credsOf, navigator, []).get !== get; } catch (e) { return false; }
    };
    replace(PKC, 'isConditionalMediationAvailable', (original, self, args) =>
      flows.conditional ? apply(original, self, args) : apply(resolved, P, [takenOver()]));
    replace(PKC, 'isUserVerifyingPlatformAuthenticatorAvailable', (original, self, args) =>
      flows.create ? apply(original, self, args) : apply(resolved, P, [false]));
    replace(PKC, 'getClientCapabilities', (original, self, args) => apply(then, apply(original, self, args), [caps => {
      if (caps !== null && typeof caps === 'object') {
        if (!flows.conditional) {
          caps.conditionalGet = takenOver();
          caps.conditionalCreate = false;
        }
        if (!flows.create) {
          caps.passkeyPlatformAuthenticator = false;
          caps.userVerifyingPlatformAuthenticator = false;
        }
        if (!flows.get) caps.hybridTransport = false;
        if (!flows.immediate) caps.immediateGet = false;
      }
      return caps;
    }]));
    state(true);
    return true;
  };
  return install();
}))JS";

// Lightweight passkey gate bootstrap: installs lazy property traps on PublicKeyCredential, CredentialsContainer, and
// Navigator.prototype.credentials instead of compiling full kPasskeyGate and 5 Proxy stand-ins on every subframe.
// On first access to any of those 3 APIs, restores native descriptors and synchronously runs full kPasskeyGate.
const char kPasskeyKeeper[] = R"JS((function (armNative, allowDeferred) {
  const win = window, later = win.queueMicrotask, timer = win.setTimeout;
  const def = Object.defineProperty, desc = Object.getOwnPropertyDescriptor, apply = Reflect.apply;
  let tries = 0, armed = false, installed = false;
  let origPKC = null, origCreds = null, origNavCreds = null;
  const restore = () => {
    try { if (origPKC) def(win, 'PublicKeyCredential', origPKC); } catch (e) {}
    try { if (origCreds) def(win, 'CredentialsContainer', origCreds); } catch (e) {}
    try {
      const np = win.Navigator && win.Navigator.prototype;
      if (np && origNavCreds) def(np, 'credentials', origNavCreds);
    } catch (e) {}
  };
  const arm = () => {
    if (armed) return;
    armed = true;
    restore();
    try { armNative(); } catch (e) {}
  };
  const setup = () => {
    if (armed || installed) return true;
    const Creds = win.CredentialsContainer, PKC = win.PublicKeyCredential;
    if (typeof Creds !== 'function' || typeof PKC !== 'function') {
      if (allowDeferred) {
        if (tries === 0 && typeof later === 'function') { tries = 1; apply(later, win, [setup]); }
        else if (tries === 1 && typeof timer === 'function') { tries = 2; apply(timer, win, [setup, 0]); }
      }
      return false;
    }
    const dPKC = desc(win, 'PublicKeyCredential');
    const dCreds = desc(win, 'CredentialsContainer');
    const np = win.Navigator && win.Navigator.prototype;
    const dNav = np ? desc(np, 'credentials') : null;
    if (!dPKC || !dPKC.configurable || !('value' in dPKC) ||
        !dCreds || !dCreds.configurable || !('value' in dCreds) ||
        !dNav || !dNav.configurable || !dNav.get) {
      arm();
      return true;
    }
    installed = true;
    origPKC = dPKC; origCreds = dCreds; origNavCreds = dNav;
    def(win, 'PublicKeyCredential', {
      configurable: true, enumerable: dPKC.enumerable,
      get() { arm(); return win.PublicKeyCredential; },
      set(v) { arm(); win.PublicKeyCredential = v; }
    });
    def(win, 'CredentialsContainer', {
      configurable: true, enumerable: dCreds.enumerable,
      get() { arm(); return win.CredentialsContainer; },
      set(v) { arm(); win.CredentialsContainer = v; }
    });
    def(np, 'credentials', {
      configurable: true, enumerable: dNav.enumerable,
      get() { arm(); return apply(dNav.get, this, []); }
    });
    return true;
  };
  return setup();
}))JS";

// Which WebAuthn flows go to Chromium (kPasskeyGate). DEW_ENGINE_PASSKEY_DIALOG (the app sets it before Chromium
// starts when the engine has Chromium patch 0029, whose passkey dialog the app shows as its own card) lets modal
// sign-ins (`get`) and creates through: their security key, phone and account steps are Dew's then. Passkey autofill,
// immediate sign-ins and Digital Credentials stay off (Chromium's dropdown, its immediate sign-in sheet, which offers
// only what Chromium itself holds, and its phone dialog). DEW_ENGINE_CHROMIUM_PASSKEYS (renderers get the app's
// environment) lets flows through for tests' positive controls and measurements: `conditional` (passkey autofill:
// Chromium's dropdown entries), `get` (modal sign-in: its security key, phone and account dialogs), `create` (its
// create dialogs; also says platform passkeys are there when they are), `digital` (Digital Credentials: its phone
// dialog), `immediate` (an immediate sign-in, `uiMode: 'immediate'` with a passkey or passwords only: its immediate
// sheet; also says immediateGet), or `all`. DEW_ENGINE_PASSKEY_STORE (the app sets it when the engine has Chromium
// patch 0067, Dew's own passkey store) lets passkey autofill through too: Chromium hands its passkeys to Dew's list
// under the field, never to its dropdown.
struct PasskeyFlows {
  bool dialog = false;
  bool conditional = false;
  bool get = false;
  bool create = false;
  bool digital = false;
  bool immediate = false;
  bool all() const { return conditional && get && create && digital && immediate; }
};
const PasskeyFlows kChromiumPasskeyFlows = [] {
  PasskeyFlows flows;
  const char* env = getenv("DEW_ENGINE_CHROMIUM_PASSKEYS");
  const std::string list = env ? "," + std::string(env) + "," : "";
  auto listed = [&](const char* name) {
    return list.find(",all,") != std::string::npos || list.find("," + std::string(name) + ",") != std::string::npos;
  };
  const bool dialog = getenv("DEW_ENGINE_PASSKEY_DIALOG") != nullptr;
  flows.dialog = dialog;
  flows.conditional = (dialog && getenv("DEW_ENGINE_PASSKEY_STORE") != nullptr) || listed("conditional");
  flows.get = dialog || listed("get");
  flows.create = dialog || listed("create");
  flows.digital = listed("digital");
  flows.immediate = listed("immediate");
  return flows;
}();

// Patch 0049: when the framework enforces passkey gating natively in Blink (and DEW_ENGINE_PASSKEY_DIALOG is
// active, not overridden by DEW_PASSKEY_JS_GATE), skip JS passkey keeper/gate injection and OnLoadStart V8 context
// creation entirely across all frames.
bool NativePasskeyGateActive() {
  static const bool active = []() -> bool {
    if (!kChromiumPasskeyFlows.dialog || getenv("DEW_PASSKEY_JS_GATE") != nullptr) {
      return false;
    }
    std::string lookup;
    return FrameworkExport("native_passkey_gate_v1", lookup) != nullptr;
  }();
  return active;
}

// Built-in Chrome Web Store scripts kept directly in the renderer helper (instead of serializing ~7.5 KB over IPC on
// every browser creation from DewEngineCore).
const std::vector<UserScript>& BuiltInWebStoreScripts() {
  static const std::vector<UserScript> scripts = [] {
    std::vector<UserScript> out;
    {
      UserScript s;
      s.name = "dew-webstore";
      s.source = R"JS((() => { let tries = 0; const install = () => { const wp = window.chrome && chrome.webstorePrivate;if (!wp || typeof wp.beginInstallWithManifest3 !== 'function') { if (++tries < 400) setTimeout(install, 25); return; }if (wp.beginInstallWithManifest3.__dew) return;const orig = wp.beginInstallWithManifest3; let seq = 0; const pending = new Map(); const handled = new Set();const put = (name, fn) => { try { wp[name] = fn; } catch (e) {} if (wp[name] !== fn) { try { Object.defineProperty(wp, name, { value: fn }); } catch (e) {} } };Object.defineProperty(window, '__dewInstallResume', { value: (n, ok) => { const p = pending.get(n); if (!p) return false;  pending.delete(n); const cb = p.args.find(a => typeof a === 'function');  if (ok === 'handled') { handled.add(p.args[0] && p.args[0].id); if (cb) cb('success'); p.resolve('success'); }  else if (ok) { try { const r = orig.apply(wp, p.args);      if (r && typeof r.then === 'function') r.then(p.resolve, p.reject); else p.resolve(r); }    catch (e) { p.reject(e); } }  else if (cb) { cb('user_cancelled'); p.resolve(); } else { p.reject(new Error('User cancelled install')); }  return true; } });if (typeof wp.completeInstall === 'function') { const complete = wp.completeInstall;  put('completeInstall', function (id, ...rest) { if (!handled.has(id)) return complete.apply(wp, [id, ...rest]);    handled.delete(id); const cb = rest.find(a => typeof a === 'function'); if (cb) { cb(); return; } return Promise.resolve(); }); }if (typeof wp.isInIncognitoMode === 'function') {  put('isInIncognitoMode', function (...a) { const cb = a.find(x => typeof x === 'function'); if (cb) { cb(false); return; } return Promise.resolve(false); }); }const wrapped = function (details, ...rest) { details = { ...details, enableLauncher: true }; const n = ++seq; let perms = [];  try { const m = JSON.parse(details.manifest || '{}'); const hp = m.host_permissions || [];    const cs = (m.content_scripts || []).flatMap(c => c.matches || []);    perms = [...(m.permissions || []), ...hp, ...cs].filter(x => typeof x === 'string'); perms = [...new Set(perms)]; } catch (e) {}  return new Promise((resolve, reject) => { pending.set(n, { args: [details, ...rest], resolve, reject });    window.dew.postMessage('__dew.install', JSON.stringify({ seq: n, id: details.id, name: details.localizedName || details.id,      icon: details.iconUrl || '', permissions: perms, manifest: details.manifest || '' })); }); };wrapped.__dew = true; try { wp.beginInstallWithManifest3 = wrapped; } catch (e) {}if (wp.beginInstallWithManifest3 !== wrapped) { try { Object.defineProperty(wp, 'beginInstallWithManifest3', { value: wrapped }); } catch (e) {} }}; install(); })();)JS";
      s.start = true;
      s.all_frames = false;
      s.matches.push_back(ParseMatchPattern("https://chromewebstore.google.com/*"));
      out.push_back(std::move(s));
    }
    {
      UserScript s;
      s.name = "dew-webstore-labels";
      s.source = R"JS((() => { const brand = /\b(?:Google\s)?Chrome\b/; const english = /^(?:Add to|Remove from) Chrome$/;const text = el => (el.textContent || '').trim(); const nag = b => /^276336;/.test(b.getAttribute('jslog') || '');const shown = el => !el.closest('[aria-hidden="true"]');const title = () => { for (const h of document.querySelectorAll('main h1')) if (shown(h)) return h; return null; };const named = scope => [...scope.querySelectorAll('button')].filter(b => !nag(b) && brand.test(text(b)));let item = null; let itemTitle = null;const find = () => { const h1 = title();  if (!item || !item.isConnected || h1 !== itemTitle) { item = null; itemTitle = h1;    const header = h1 && (h1.closest('main section') || (h1.parentElement && h1.parentElement.parentElement));    const near = header ? named(header) : []; if (near.length === 1) item = near[0]; }  return [...(item ? [item] : []), ...[...document.querySelectorAll('button')].filter(b => b !== item && english.test(text(b)) && shown(b))]; };const rename = b => { const w = document.createTreeWalker(b, NodeFilter.SHOW_TEXT);  for (let n; (n = w.nextNode());) { const t = n.nodeValue.replace(brand, 'Dew'); if (t !== n.nodeValue) n.nodeValue = t; } };const hide = el => { if (!el || el.style.display === 'none' || el.querySelector('h1') || !brand.test(el.textContent || '')) return;  if (el.querySelectorAll('button').length !== 1 || text(el).length > 300) return;  el.style.setProperty('display', 'none', 'important'); };const card = 'header > [role=dialog][aria-labelledby=promo-header]'; const callout = 'div:has(> iframe[name=callout])';const sheet = document.createElement('style');sheet.textContent = card + ':not([data-dew-keep]), ' + callout + ':not([data-dew-keep]) { display: none !important; }';const words = el => { let t = ''; const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);  for (let n; (n = w.nextNode());) if (!n.parentElement.closest('script, style, noscript, template')) t += n.nodeValue + ' ';  return t.replace(/Chrome Web Store/g, '').trim(); };const mark = (el, keep) => { if (keep !== el.hasAttribute('data-dew-keep')) el.toggleAttribute('data-dew-keep', keep); };const other = scope => { const t = words(scope); return !!t && !brand.test(t); };const frames = new WeakSet(); const docs = new WeakSet(); const said = new WeakMap();const inside = f => { try { const d = f.contentDocument; if (d && !docs.has(d)) { docs.add(d);    new MutationObserver(run).observe(d, { childList: true, subtree: true, characterData: true }); } return d && d.body; } catch (e) { return null; } };addEventListener('message', e => { if (e.origin !== 'https://ogs.google.com' || !e.data || typeof e.data.dewCallout !== 'boolean') return;  for (const f of document.querySelectorAll('div > iframe[name=callout]')) if (f.contentWindow === e.source) {    said.set(f, e.data.dewCallout); f.parentElement.setAttribute('data-dew-callout', e.data.dewCallout ? 'other' : 'chrome'); run(); } });const hideNags = () => { if (!sheet.isConnected && document.documentElement) document.documentElement.appendChild(sheet);  for (const c of document.querySelectorAll(card)) mark(c, !!c.querySelector('h1') || other(c));  for (const f of document.querySelectorAll('div > iframe[name=callout]')) {    if (!frames.has(f)) { frames.add(f); f.addEventListener('load', run); } const body = inside(f);    mark(f.parentElement, body ? other(body) : said.get(f) === true); }  for (const b of document.querySelectorAll('main button[jslog^="276336;"]')) {    let box = b.closest('div:has(> div > div > button[jslog^="276336;"])');    while (box && box.parentElement && box.parentElement.tagName === 'DIV' && box.parentElement.childElementCount === 1) box = box.parentElement;    hide(box); } };function run() { for (const b of find()) rename(b); hideNags(); }run(); new MutationObserver(run).observe(document, { childList: true, subtree: true, characterData: true,  attributes: true, attributeFilter: ['aria-hidden'] }); })();)JS";
      s.start = true;
      s.all_frames = false;
      s.matches.push_back(ParseMatchPattern("https://chromewebstore.google.com/*"));
      out.push_back(std::move(s));
    }
    {
      UserScript s;
      s.name = "dew-webstore-callout";
      s.source = R"JS((() => { const store = 'https://chromewebstore.google.com';if (window.top === window || !location.ancestorOrigins || location.ancestorOrigins[0] !== store) return;const brand = /\b(?:Google\s)?Chrome\b/;const words = el => { let t = ''; const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);  for (let n; (n = w.nextNode());) if (!n.parentElement.closest('script, style, noscript, template')) t += n.nodeValue + ' ';  return t.replace(/Chrome Web Store/g, '').trim(); };let told = null; const tell = () => { const root = document.body || document.documentElement; if (!root) return; const t = words(root);  const keep = !!t && !brand.test(t); if (keep !== told) { told = keep; parent.postMessage({ dewCallout: keep }, store); } };tell(); new MutationObserver(tell).observe(document, { childList: true, subtree: true, characterData: true }); })();)JS";
      s.start = false;
      s.all_frames = true;
      s.matches.push_back(ParseMatchPattern("https://ogs.google.com/widget/callout*"));
      s.matches.push_back(ParseMatchPattern("https://ogs.google.com/u/*/widget/callout*"));
      out.push_back(std::move(s));
    }
    return out;
  }();
  return scripts;
}

// A native function the print hold calls (`dewShown`, `onShown`).
class PrintHoldNative : public CefV8Handler {
 public:
  using Fn = std::function<CefRefPtr<CefV8Value>(const CefV8ValueList&)>;
  explicit PrintHoldNative(Fn fn) : fn_(std::move(fn)) {}
  bool Execute(const CefString&, CefRefPtr<CefV8Value>, const CefV8ValueList& arguments, CefRefPtr<CefV8Value>& retval,
               CefString&) override {
    retval = fn_(arguments);
    if (!retval) {
      retval = CefV8Value::CreateUndefined();
    }
    return true;
  }

 private:
  Fn fn_;
  IMPLEMENT_REFCOUNTING(PrintHoldNative);
};

std::string NativeRandomHex(size_t byte_count = 16) {
  std::vector<uint8_t> buf(byte_count);
  arc4random_buf(buf.data(), buf.size());
  static constexpr char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(byte_count * 2);
  for (uint8_t b : buf) {
    out.push_back(kHex[b >> 4]);
    out.push_back(kHex[b & 0x0f]);
  }
  return out;
}

CefRefPtr<CefV8Value> CreateNativeRandFn() {
  return CefV8Value::CreateFunction("dewRand", new PrintHoldNative([](const CefV8ValueList&) -> CefRefPtr<CefV8Value> {
                                      return CefV8Value::CreateString(NativeRandomHex(12));
                                    }));
}

// Reads the document's committed HTML security origin (`window.origin`) in an entered V8 context.
// Returns "" for opaque origins (e.g. sandboxed iframes without allow-same-origin) and non-http(s) origins.
std::string ReadContextSecurityOrigin(CefRefPtr<CefV8Context> ctx) {
  if (!ctx || !ctx->IsValid()) {
    return std::string();
  }
  CefRefPtr<CefV8Value> global = ctx->GetGlobal();
  CefRefPtr<CefV8Value> orig = global ? global->GetValue("origin") : nullptr;
  if (!orig || !orig->IsString()) {
    return std::string();
  }
  std::string s = orig->GetStringValue().ToString();
  if (s.rfind("https://", 0) == 0 || s.rfind("http://", 0) == 0) {
    return s;
  }
  return std::string();
}

// Extracts only the allowlisted primitive fields of a password-dispatch reply (created via { __proto__: null }),
// never enumerating arbitrary properties or touching Object.prototype.
CefRefPtr<CefDictionaryValue> PasswordReplyToDict(CefRefPtr<CefV8Value> res) {
  CefRefPtr<CefDictionaryValue> dict = CefDictionaryValue::Create();
  if (!res || !res->IsObject()) {
    return dict;
  }
  static constexpr const char* kBoolKeys[] = {
      "user", "pass", "submitted", "notLogin", "needsAllow", "cantSend", "code", "partialCode", "incomplete"};
  static constexpr const char* kStringKeys[] = {"button", "codeKind"};
  for (const char* k : kBoolKeys) {
    if (res->HasValue(k)) {
      CefRefPtr<CefV8Value> v = res->GetValue(k);
      if (v && v->IsBool()) {
        dict->SetBool(k, v->GetBoolValue());
      }
    }
  }
  for (const char* k : kStringKeys) {
    if (res->HasValue(k)) {
      CefRefPtr<CefV8Value> v = res->GetValue(k);
      if (v && v->IsString()) {
        dict->SetString(k, v->GetStringValue());
      }
    }
  }
  return dict;
}

std::string PasswordReplyDictToJSON(CefRefPtr<CefDictionaryValue> dict) {
  if (!dict) {
    return "null";
  }
  CefRefPtr<CefValue> out = CefValue::Create();
  out->SetDictionary(dict);
  return CefWriteJSON(out, JSON_WRITER_DEFAULT).ToString();
}

// Tracks media elements through capture-phase listeners. Reports
// "<audible><hasVideo><inPiP><protectedVideo>" when it changes. WebAudio-only sound is not detected (documented gap).
// Protected video: a video with media keys (EME: Widevine on Crunchyroll, Netflix…), playing or paused. A capture of the
// page takes it off its own layer for the frame it's taken from, on screen too: the engine doesn't capture such a page.
// Taking it out of the page fires nothing that reaches the document (a removed video's events stay on it), so while one
// is reported it's looked for again every second. A media element's events don't leave a shadow root, and one that was
// never put in the document sends none to it: `play` is wrapped (a proxy, so it still reads as native) to hear those
// elements on themselves.
//
// With the bits, the frame's media session (the sidebar's player card), a JSON string, "" when there is none:
// {"p": playing 1/0, "t": title, "a": artist, "n": can go to the next track 1/0, "v": to the previous one 1/0, "c": what
// it follows is a video in the page that may go to Picture in Picture 1/0, "d": this document's id}. A
// session starts with sound the person could hear from an element (a muted autoplaying video never starts one, nor does
// a sound under 5 s: a chat's ding, as in Chrome's own media controls), follows that element while it's paused, and ends
// when it has ended, emptied, or left the page; a page without elements has one
// when it took `play` / `pause` action handlers and its Web Audio was heard. Title and artist are what the page told
// `navigator.mediaSession` ("" when it told nothing: the app shows the page's title). The page's action handlers are
// kept as it sets them (`setActionHandler`, wrapped the same way): next and previous can only be asked of them.
//
// Returns the control the engine calls ("dew.mediactl"): "play", "pause", "next", "previous", with the id of the
// document the button was pressed for: one meant for a document that just left does nothing in the next one.
const char kMediaObserver[] = R"JS((function (report, triggerEl, fromKeeper, nativeMediaHook, drmWatch, nativeAudioTap) {
  const docId = Math.random().toString(36).slice(2, 10) + Date.now().toString(36);
  let last = '', lastSession = '', sessionPlays = false, pollEvery = 0, pending = false, soonQueued = false, protPoll = 0, metaPoll = 0;
  const known = new Set();
  const wasConnected = new WeakSet(), heard = new WeakSet();
  const handlers = new Map();  // the page's media session action handlers
  let current = null;          // the element the session follows
  let lastPlayer = null;       // the one it followed until its media ended or was taken away: it may load what's next
  // Web Audio alone can be the session only in a document no element ever was: an element's sound routed through Web
  // Audio is the element's session, and over with it.
  let webAudioHeard = false, hadElement = false;
  const stringify = JSON.stringify;  // the engine reads this text: not what the page may make of `JSON` later
  const clip = v => (typeof v === 'string' ? v : '').slice(0, 200);
  const audibleNow = el => !el.paused && !el.ended && el.readyState > 1 && !el.muted && el.volume > 0;
  // Between two things a player plays: not ended, not failed, not yet able to play on, still the page's, and either
  // given a new source, or emptied while the page still says it has media (its media session's title or play / pause
  // handlers). YouTube empties its player between an ad and the next ad or the video, 6 to 8 s with no source at all
  // (no src, NETWORK_EMPTY), and keeps its session's title throughout. A page whose media is over
  // with nothing to follow says so by clearing its session, or by the player ending; it's over then.
  const hasSource = el => { try { return !!(el.getAttribute('src') || el.srcObject || el.querySelector('source[src]')); } catch (e) { return false; } };
  const declaresMedia = () => {
    if (handlers.has('play') || handlers.has('pause')) return true;
    try { return !!(navigator.mediaSession && navigator.mediaSession.metadata); } catch (e) { return false; }
  };
  const loadingNext = el => !el.ended && !el.error && el.readyState < 3 && (el.isConnected || heard.has(el)) &&
    (hasSource(el) || declaresMedia());
  const session = () => {
    let playing;
    if (current) {
      playing = !current.paused && !current.ended;
    } else if (!hadElement && webAudioHeard && (handlers.has('play') || handlers.has('pause'))) {
      // Playing when the page says so, or is heard and doesn't say it's paused. Silent, it's paused (its `pause`
      // handler may say nothing of the playback state): the card can play it again.
      let state = '';
      try { state = navigator.mediaSession.playbackState; } catch (e) {}
      playing = state === 'playing' || (state !== 'paused' && webAudioAudible);
    } else {
      return '';
    }
    let title = '', artist = '';
    try {
      const m = navigator.mediaSession && navigator.mediaSession.metadata;
      if (m) { title = clip(m.title); artist = clip(m.artist); }
    } catch (e) {}
    sessionPlays = playing;
    const video = current && current.tagName === 'VIDEO' && current.isConnected && current.readyState > 0 &&
      !current.disablePictureInPicture && document.pictureInPictureEnabled;
    return stringify({ p: playing ? 1 : 0, t: title, a: artist, n: handlers.has('nexttrack') ? 1 : 0,
                       v: handlers.has('previoustrack') ? 1 : 0, c: video ? 1 : 0, d: docId });
  };
  const compute = () => {
    pending = false;
    wrapSession();
    let audible = false, video = false, playingVideo = false, prot = false, sounding = null, elementHeard = false;
    const nowPlaying = new Set();
    const els = new Set(known);
    document.querySelectorAll('video,audio').forEach(e => els.add(e));
    for (const el of els) {
      if (el.isConnected) {
        wasConnected.add(el);
      } else if (wasConnected.has(el) || !heard.has(el)) {
        // Taken out of the page. One that was never in it (a player made in script) stays while it's heard on itself.
        known.delete(el);
        if (current === el) current = null;
        continue;
      }
      const playing = !el.paused && !el.ended && el.readyState > 1;
      if (playing && !el.muted && el.volume > 0) {
        audible = true;
        elementHeard = true;
        if (!(el.duration < 5) && (!sounding || el === current)) sounding = el;
      }
      // A video that isn't in this document (a canvas/WebGL texture source, or moved into Document Picture in Picture)
      // is nothing to show or hold captures for in this window. Buffering (HAVE_CURRENT_DATA) or seeking doesn't count
      // as playing frames so the 0.4 s hold can start, while removal watching stays on so Document PiP moves still fire.
      const inDoc = el.isConnected && el.ownerDocument === document;
      if (inDoc && el.tagName === 'VIDEO' && el.readyState > 0 && playing) {
        watchPlaying(el);
        nowPlaying.add(el);
        if (!el.seeking && el.readyState > 2) playingVideo = true;
        if (!el.disablePictureInPicture) video = true;
      }
      if (inDoc && el.tagName === 'VIDEO' && el.mediaKeys) prot = true;
      if (!el.isConnected && el.paused && el !== current) known.delete(el);
    }
    watchRemoval(nowPlaying);
    if (sounding && !(current && audibleNow(current))) { current = sounding; hadElement = true; }
    // Ended, or its media taken away: the session is over (the next track starts one again); unless the player is
    // already loading what comes next. Asked of the player itself, never timed: YouTube leaves 6 to 8 s with nothing
    // playing between an ad and the next ad or the video, a playlist a moment between two tracks;
    // the same player, still in the page, has a new source it's fetching. The session goes on through it, not playing,
    // until the player plays, or ends, or is emptied with nothing to load.
    if (current && (current.ended || current.readyState === 0) && !loadingNext(current)) { lastPlayer = current; current = null; }
    if (!current && lastPlayer) {
      if (loadingNext(lastPlayer)) current = lastPlayer;
      else if (!lastPlayer.isConnected && !heard.has(lastPlayer)) lastPlayer = null;
    }
    if (current) lastPlayer = null;
    if (webAudioAudible) { audible = true; webAudioHeard = true; }
    const pip = !!document.pictureInPictureElement;
    const bits = (audible ? '1' : '0') + (video ? '1' : '0') + (pip ? '1' : '0') + (prot ? '1' : '0') + (playingVideo ? '1' : '0');
    const now = session();
    if (bits !== last || now !== lastSession) { last = bits; lastSession = now; report(bits, now); }
    const wantProtPoll = prot && !document.hidden;
    if (wantProtPoll && !protPoll) protPoll = setInterval(schedule, 1000);
    else if (!wantProtPoll && protPoll) { clearInterval(protPoll); protPoll = 0; }
    // Looked at again while there is a session: a field of its metadata changed, or its element taken out of the
    // page, says nothing. Every 2 s while it plays, every 15 s paused. And every 2 s while something is heard with no
    // session: what keeps it from being one (its length under 5 s, its readiness) can change without an event that
    // reaches here (a player's media source growing from an ad's few seconds to the video's length). An element's sound
    // only: Web Audio alone has its own level poll.
    const every = now === '' ? (elementHeard ? 2000 : 0) : sessionPlays ? 2000 : 15000;
    if (every !== pollEvery) {
      if (metaPoll) clearInterval(metaPoll);
      pollEvery = every;
      metaPoll = every ? setInterval(schedule, every) : 0;
    }
  };
  const schedule = () => { if (!pending) { pending = true; setTimeout(compute, 50); } };
  // A hidden page's timers run once a second: there, what starts or stops the sound is said at once.
  const soon = () => {
    if (soonQueued) return;
    soonQueued = true;
    queueMicrotask(() => { soonQueued = false; compute(); });
  };
  // Web Audio: tap every node connected to a context's destination with an analyzer (not connected onward, so it
  // changes nothing audible) and poll the output level while a context runs — like Chrome's audible indicator,
  // which follows actual output power, not merely a running context.
  // Back off from 400 ms to 2000 ms after 3 consecutive silent ticks (2500 ms while hidden and silent) so silent
  // analytics/player AudioContexts don't wake the renderer 2.5 times a second at idle.
  let webAudioAudible = false, poll = 0, silentTicks = 0;
  const taps = [];  // {ctx, analyzer}: WeakRefs
  const buf = new Float32Array(256);
  const scheduleWebAudioPoll = delay => {
    if (poll) return;
    poll = setTimeout(() => { poll = 0; measure(); }, delay);
  };
  const ensureWebAudioPoll = () => {
    silentTicks = 0;
    if (!poll) scheduleWebAudioPoll(400);
  };
  const measure = () => {
    let any = false, running = 0;
    for (let i = taps.length - 1; i >= 0; i--) {
      const t = taps[i], ctx = t.ctx.deref(), analyser = t.analyser.deref();
      if (!ctx || !analyser || ctx.state === 'closed') { taps.splice(i, 1); continue; }
      if (ctx.state !== 'running') continue;
      running++;
      analyser.getFloatTimeDomainData(buf);
      let peak = 0;
      for (let j = 0; j < buf.length; j++) { const v = Math.abs(buf[j]); if (v > peak) peak = v; }
      if (peak > 0.001) any = true;
    }
    if (any !== webAudioAudible) { webAudioAudible = any; schedule(); }
    if (!running) { silentTicks = 0; return; }
    if (any) {
      silentTicks = 0;
      scheduleWebAudioPoll(400);
    } else if (document.hidden) {
      // Keep a low-frequency background check while an AudioContext stays running so background Web Audio
      // starting later still updates the speaker badge and protects the tab from auto-suspension.
      silentTicks = 3;
      scheduleWebAudioPoll(10000);
    } else {
      silentTicks++;
      scheduleWebAudioPoll(silentTicks >= 3 ? 2000 : 400);
    }
  };
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden && taps.length) {
      silentTicks = 0;
      if (!poll) measure();
    }
  });
  let tapAudioDest = null;
  try {
    const AN = window.AudioNode, AD = window.AudioDestinationNode;
    if (AN && AD && !AN.prototype.connect.__dewTap) {
      const connect = AN.prototype.connect;
      const tapped = new WeakMap();
      tapAudioDest = (src, dest) => {
        try {
          if (src && dest instanceof AD && dest.context && dest.context.createAnalyser) {
            const ctx = dest.context;
            let a = tapped.get(ctx);
            if (!a) {
              a = ctx.createAnalyser(); a.fftSize = 256;
              tapped.set(ctx, a);
              taps.push({ ctx: new WeakRef(ctx), analyser: new WeakRef(a) });  // never keeps a context alive
              if (ctx.addEventListener) {
                ctx.addEventListener('statechange', () => {
                  if (ctx.state === 'running') ensureWebAudioPoll();
                  else if (poll) measure();
                });
              }
            }
            // AudioNode.connect(sameDestination) is idempotent per Web Audio spec, while calling it without a
            // source-seen skip ensures src.disconnect() followed by reconnecting to ctx.destination restores the tap.
            connect.call(src, a);
            if (ctx.state === 'running') ensureWebAudioPoll();
          }
        } catch (e) {}
      };
      // When patch 0056's native Blink AudioNode::connect hook is active, Blink owns destination tapping for both
      // normal and pre-cached AudioNode.prototype.connect calls; the wrapper keeps __dewTap for diagnostics only.
      const wrapped = function (dest, ...rest) {
        const r = connect.call(this, dest, ...rest);
        if (!nativeAudioTap) tapAudioDest(this, dest);
        return r;
      };
      wrapped.__dewTap = true;
      Object.defineProperty(AN.prototype, 'connect', { value: wrapped, configurable: true, writable: true });
    }
  } catch (e) {}
  const events = ['play', 'playing', 'pause', 'ended', 'volumechange', 'emptied', 'loadeddata', 'loadedmetadata', 'encrypted',
                  'waitingforkey', 'enterpictureinpicture', 'leavepictureinpicture', 'durationchange', 'canplay', 'loadstart'];
  const edges = new Set(['play', 'playing', 'pause', 'ended', 'emptied']);
  const onEvent = e => {
    if (e.target instanceof HTMLMediaElement) known.add(e.target);
    if (edges.has(e.type) && document.hidden) soon();
    schedule();
  };
  // A video playing in the page is heard on itself too, for how it stops: taken out of the page, the pause the browser
  // makes is the element's alone (the document's listeners never hear it), and a muted one with no session has no poll
  // to notice it gone. Only ever a video that played; nothing runs while nothing plays.
  const watchedVideos = new WeakSet();
  const watchPlaying = el => {
    if (watchedVideos.has(el)) return;
    watchedVideos.add(el);
    for (const t of ['pause', 'ended', 'emptied', 'leavepictureinpicture', 'waiting', 'seeking', 'seeked', 'playing', 'canplay']) el.addEventListener(t, onEvent, true);
  };
  // And while a video plays, its document (or shadow root) is watched for it being taken out: one in Picture in
  // Picture plays on out of the page, with no event at all. Only nodes taken out, only while one plays; let go of as
  // soon as none does.
  let playingVideos = new Set(), removalWatch = null, watchedRoots = new Set();
  const watchRemoval = playing => {
    playingVideos = playing;
    if (!playing.size) {
      if (removalWatch) { removalWatch.disconnect(); removalWatch = null; watchedRoots = new Set(); }
      return;
    }
    if (!removalWatch) {
      removalWatch = new MutationObserver(records => {
        if (!records.some(r => r.removedNodes.length)) return;
        for (const v of playingVideos) if (!v.isConnected || v.ownerDocument !== document) { schedule(); return; }
        watchRoots();   // still in the page: moved, maybe into a root not watched yet
      });
    }
    watchRoots();
  };
  // Each playing video's root, and each shadow host's root out to the document: a host taken out takes the video with
  // it. Again after a move, for a root it came into.
  const watchRoots = () => {
    for (const v of playingVideos) {
      // All the way out: a root watched already may sit in a root it was moved into since.
      for (let root = v.getRootNode(); root; root = root.host ? root.host.getRootNode() : null) {
        if (watchedRoots.has(root)) continue;
        watchedRoots.add(root);
        removalWatch.observe(root, { childList: true, subtree: true });
      }
    }
  };
  // What keeps a song or a video from playing goes to the engine's log, a few times per document at most: the
  // element's error (a codec, a decode or a decryption failure) and the key system's refusals (songs that don't
  // play on Spotify, for one), so a failing one leaves its reason. Never the page's own content: codes, the
  // browser's message, the media type.
  let errorsTold = 0;
  const tell = text => {
    if (errorsTold >= 20) return;
    errorsTold++;
    try { report(last || '00000', lastSession, clip(text)); } catch (e) {}
  };
  // Nothing the page made is read beyond what the browser itself sets (the error, the key statuses), and no promise of
  // the page's gets a handler: its own error reporting sees what it always did.
  const typeOf = el => { try { return (el.currentSrc || '').split(':')[0] || 'none'; } catch (e) { return '?'; } };
  const told = new WeakSet();
  const onError = e => {
    const el = e.target;
    if (!(el instanceof HTMLMediaElement) || !el.error || told.has(el.error)) return;
    told.add(el.error);  // heard on the document and on the element itself: once
    tell(`element ${el.tagName.toLowerCase()} error ${el.error.code} "${el.error.message || ''}" src ${typeOf(el)}`);
    if (drmWatch && e.isTrusted && el.mediaKeys) {
      // A player emptying its element (`src = ''`) fails with code 4 and no source left: `source` says which.
      drm({ kind: 'media-error', code: el.error.code, keys: true, source: el.getAttribute('src') !== '' && !!(el.currentSrc || el.srcObject),
            keySystem: (keysKS && keysKS.get(el.mediaKeys)) || null });
    }
  };
  // Protected playback's failures, for WebKit routing's funnel (the app's ProtectedPlaybackClassifier judges them), only
  // while Settings › Advanced › Experimental "Play protected video with WebKit" is on (`drmWatch`: the browser's flag
  // when the document started, then "dew.drmwatch" through the control below; never on, none of these hooks is
  // installed; turned off, they report nothing): the key system a
  // page asked for and was refused when it never got one and media on the page then fails, a key session's generateRequest / update
  // refused, keys gone output-restricted or internal-error (with how many are still usable: one restricted beside a
  // usable one is a quality cap), an element's error while it has media keys, and `waitingforkey` with no playback for
  // 10 s of visible, playing time (a pause keeps what was counted, hidden then shown starts again; any progress ends
  // it; an `update` since the wait began says a license came). Turned off, the wrappers call straight through. Facts only, a few per document. The page's promises are handed back as promises that settle the
  // same way (a refusal the page doesn't handle still surfaces as unhandled), never the page's own with a handler added.
  let drmTold = 0;
  const drm = o => {
    if (!drmWatch || drmTold >= 20) return;
    drmTold++;
    o.trusted = true;
    try { report(last || '00000', lastSession, '', stringify(o)); } catch (e) {}
  };
  // Made with the hooks (`installDrm`): a document with the watch off allocates none of the watch's maps.
  let keysKS = null, sessionKS = null;
  const promiseThen = Promise.prototype.then, WeakRefOf = WeakRef;
  const settled = (p, ok, bad) => Reflect.apply(promiseThen, p, [v => { try { ok && ok(v); } catch (e) {} return v; },
                                                                 err => { try { bad && bad(err); } catch (e) {} throw err; }]);
  let granted = false, refused = null, refusalTold = false, lastUpdate = 0;
  // Only the protected key systems the app's classifier knows (FairPlay, Widevine, PlayReady) take the refusal slot or
  // count as granted: a probe of another (Clear Key, an unknown one) never hides a later Widevine refusal.
  const protectedKS = ks => /^com\.apple\.fps|^com\.widevine|playready/i.test(ks);
  // One rule for every refusal: it's told (and takes the one slot) only once media on the page actually fails, its
  // error or no progress 5 s after it's asked to play while the page shows (`watchProbe`), whenever that media loaded.
  // Media that plays is never told: an unprotected video beside a refused probe isn't protected playback failing.
  const tellRefusal = () => {
    if (refusalTold || granted || !refused || !drmWatch) return;
    refusalTold = true;
    drm({ kind: 'access-rejected', keySystem: refused, media: true, granted: granted });
  };
  // A player really loading media: a stream object, or a source that isn't the page itself. A player torn down
  // (`src = ''`, which resolves to the page, or no source and `load()`, NETWORK_EMPTY) isn't media failing. Read at the
  // failure, not when the watch began.
  const playerLoading = el => {
    if (el.srcObject) return true;
    if (el.networkState === 0) return false;
    const url = el.hasAttribute('src') ? el.src : el.currentSrc, page = location.href;
    return !!url && url !== page && url !== page.split('#')[0];
  };
  // Made with the hooks (`installDrm`), as `keysKS`: the media watched for a refusal (each one's count, paused or
  // resumed at a visibility change), and the ones whose 5 s count runs.
  let probing = null, probeCounting = null;
  const watchProbe = el => {
    if (!probing || probing.has(el) || refusalTold) return;
    // `stuck`: visible ms with no progress since play; `since`: when this visible stretch began (-1: not counting).
    let timer = 0, at = el.currentTime, stuck = 0, since = -1;
    const ref = new WeakRefOf(el);
    const hold = () => { clearTimeout(timer); if (since >= 0) stuck += performance.now() - since; since = -1; };
    const stop = () => {
      hold();
      el.removeEventListener('error', failed, true);
      el.removeEventListener('play', played, true);
      el.removeEventListener('timeupdate', moved, true);
      probeCounting.delete(ref);
      probing.delete(el);  // its next source is watched again
    };
    const fail = () => { stop(); tellRefusal(); };
    const failed = e => { if (e.isTrusted && playerLoading(el)) fail(); };
    const moved = () => { if (!el.paused && el.currentTime > at + 0.1) stop(); };
    // Only time the page shows counts: hidden, the count holds; shown, it goes on from where it held.
    const count = () => {
      hold();
      if (document.hidden) return;
      since = performance.now();
      timer = setTimeout(check, Math.max(0, 5000 - stuck));
    };
    const check = () => {
      if (!drmWatch || refusalTold || granted || !el.isConnected || el.currentTime > at + 0.1) return stop();
      hold();
      if (el.paused || !playerLoading(el)) { probeCounting.delete(ref); return; }  // the next play asks again
      if (stuck < 5000) return count();
      fail();
    };
    const played = () => { hold(); at = el.currentTime; stuck = 0; probeCounting.add(ref); count(); };
    el.addEventListener('error', failed, true);
    el.addEventListener('play', played, true);
    el.addEventListener('timeupdate', moved, true);
    probing.set(el, count);
    if (!el.paused) played();
  };
  // A refusal watches the media with a source now; media that shows up later (its loadstart or encrypted) too.
  const watchMedia = () => {
    for (const el of document.querySelectorAll('video,audio')) if (el.currentSrc || el.srcObject) watchProbe(el);
    for (const el of known) if (el.currentSrc || el.srcObject) watchProbe(el);
  };
  const rearm = el => { if (refused && !refusalTold) watchProbe(el); };
  const wrapMethod = (proto, name, handler) => {
    try {
      const original = proto && proto[name];
      if (typeof original !== 'function') return;
      Object.defineProperty(proto, name, { configurable: true, writable: true, value: new Proxy(original, { apply: handler }) });
    } catch (e) {}
  };
  let drmInstalled = false;
  const installDrm = () => {
    if (drmInstalled) return;
    drmInstalled = true;
    keysKS = new WeakMap();
    sessionKS = new WeakMap();
    probing = new WeakMap();
    probeCounting = new Set();
    document.addEventListener('visibilitychange', () => {
      for (const ref of probeCounting) {
        const el = ref.deref(), count = el && probing.get(el);
        if (count) count(); else probeCounting.delete(ref);
      }
    }, true);
    // The flag off (turned off after these went in), every wrapper is the original: same call, its own promise.
    // When patch 0056's native Blink hook is active (nativeAudioTap), Blink reports all requestMediaKeySystemAccess
    // outcomes directly through onRmksaResult (including pre-cached references), so skip the JS wrapper here.
    if (!nativeAudioTap) {
      wrapMethod(window.Navigator && Navigator.prototype, 'requestMediaKeySystemAccess', (target, self, args) => {
        if (!drmWatch) return Reflect.apply(target, self, args);
        const ks = typeof args[0] === 'string' ? args[0] : String(args[0]);
        return settled(Reflect.apply(target, self, args), () => { if (protectedKS(ks)) granted = true; }, () => {
          if (!protectedKS(ks) || refusalTold) return;
          refused = refused || ks;
          watchMedia();
        });
      });
    }
    for (const t of ['encrypted', 'loadstart']) {
      document.addEventListener(t, e => { if (drmWatch && e.isTrusted && e.target instanceof HTMLMediaElement) rearm(e.target); }, true);
    }
    wrapMethod(window.MediaKeySystemAccess && MediaKeySystemAccess.prototype, 'createMediaKeys', (target, self, args) => {
      if (!drmWatch) return Reflect.apply(target, self, args);
      let ks = null;
      try { ks = self.keySystem; } catch (e) {}
      return settled(Reflect.apply(target, self, args), keys => { if (keys && ks) keysKS.set(keys, ks); });
    });
    wrapMethod(window.MediaKeySession && MediaKeySession.prototype, 'generateRequest', (target, self, args) =>
      !drmWatch ? Reflect.apply(target, self, args)
                : settled(Reflect.apply(target, self, args), null, () => drm({ kind: 'generate-rejected', keySystem: sessionKS.get(self) || null })));
    wrapMethod(window.MediaKeySession && MediaKeySession.prototype, 'update', (target, self, args) =>
      !drmWatch ? Reflect.apply(target, self, args)
                : settled(Reflect.apply(target, self, args), () => { lastUpdate = performance.now(); },
                          () => drm({ kind: 'update-rejected', keySystem: sessionKS.get(self) || null })));
    const stalls = new WeakMap();
    // The watched players, held weakly: one taken out of the document while paused (no timer then) can go at once,
    // without waiting for the next visibilitychange.
    const watched = new Set();
    document.addEventListener('visibilitychange', e => {
      for (const ref of watched) { const el = ref.deref(), w = el && stalls.get(el); if (w) w.arm(e); else watched.delete(ref); }
    }, true);
    const watchStall = el => {
      if (!drmWatch || stalls.has(el) || !el.mediaKeys) return;
      let since = 0, counted = 0, began = performance.now(), at = el.currentTime, timer = 0;
      const ref = new WeakRefOf(el);
      // As the WebKit watcher: the clock runs only while the page shows and the element is asked to play. A pause
      // keeps what was counted; hiding the page or coming back starts the whole wait again.
      const arm = e => {
        if (timer) counted += performance.now() - since;
        clearTimeout(timer);
        timer = 0;
        if (!el.isConnected || !drmWatch) return done();
        if (e && e.type === 'visibilitychange') { counted = 0; began = performance.now(); }
        if (document.hidden || el.paused) return;
        since = performance.now(); at = el.currentTime;
        timer = setTimeout(check, Math.max(0, 10000 - counted) + 50);
      };
      const done = () => {
        clearTimeout(timer);
        el.removeEventListener('timeupdate', moved, true);
        for (const t of ['play', 'pause']) el.removeEventListener(t, arm, true);
        watched.delete(ref);
        stalls.delete(el);
      };
      const moved = () => { if (el.currentTime > at + 0.1) done(); };
      const check = () => {
        if (!el.isConnected || !drmWatch || el.currentTime > at + 0.1) return done();
        if (document.hidden || el.paused) return arm();
        const ms = Math.round(counted + performance.now() - since);
        if (ms < 10000) { timer = setTimeout(check, 10000 - ms + 50); return; }
        drm({ kind: 'stall', stalledMs: ms, advanced: false, paused: el.paused, hidden: document.hidden, updated: lastUpdate > began,
              keySystem: keysKS.get(el.mediaKeys) || null });
        done();
      };
      el.addEventListener('timeupdate', moved, true);
      for (const t of ['play', 'pause']) el.addEventListener(t, arm, true);
      watched.add(ref);
      stalls.set(el, { arm, end: done });
      arm();
    };
    document.addEventListener('waitingforkey', e => { if (drmWatch && e.isTrusted && e.target instanceof HTMLMediaElement) watchStall(e.target); }, true);
  };
  if (drmWatch) installDrm();
  document.addEventListener('error', onError, true);
  let hookKeySession = null;
  try {
    const MK = window.MediaKeys && MediaKeys.prototype;
    if (MK && typeof MK.createSession === 'function') {
      const create = MK.createSession;
      const hookedSessions = new WeakSet();
      hookKeySession = (self, session) => {
        try {
          if (!session || hookedSessions.has(session)) return;
          hookedSessions.add(session);
          const ks = drmWatch && keysKS ? keysKS.get(self) || null : null;
          if (ks) sessionKS.set(session, ks);
          session.addEventListener('keystatuseschange', () => {
            const bad = [];
            let usable = 0;
            session.keyStatuses.forEach(s => { if (s === 'usable') usable++; else if (s !== 'status-pending') bad.push(s); });
            if (bad.length) tell(`key session statuses ${[...new Set(bad)].join(',')}`);
            const broken = bad.find(s => s === 'output-restricted' || s === 'internal-error');
            if (broken) drm({ kind: 'key-status', keySystem: ks, status: broken, usable });
          });
        } catch (e) {}
      };
      Object.defineProperty(MK, 'createSession', { configurable: true, writable: true, value: new Proxy(create, {
        apply(target, self, args) {
          const session = Reflect.apply(target, self, args);
          if (!nativeAudioTap) hookKeySession(self, session);
          return session;
        }
      }) });
    }
  } catch (e) {}
  for (const t of events) document.addEventListener(t, onEvent, true);
  // Left (another page shown, the window hidden): looked at again at once, so the player card is for what plays then.
  document.addEventListener('visibilitychange', () => { if (document.hidden) soon(); else schedule(); }, true);
  // An element in a shadow root or never put in the document: heard on itself from its first `play()`.
  const hear = el => {
    if (!el || heard.has(el)) return;
    heard.add(el);
    known.add(el);
    for (const t of events) el.addEventListener(t, onEvent, true);
    el.addEventListener('error', onError, true);
  };
  const onLateEl = el => {
    if (!el || typeof el.pause !== 'function' || (el.nodeName !== 'AUDIO' && el.nodeName !== 'VIDEO')) return;
    if (!(el.isConnected && el.getRootNode() === document)) {
      if (!el.isConnected) wasConnected.delete(el);
      hear(el);
    } else {
      known.add(el);
    }
    if (el.error) onError({ target: el, isTrusted: true });
    if (document.hidden) soon(); else schedule();
  };
  if (!fromKeeper) {
    try {
      const ep = window.Element && Element.prototype;
      if (ep && typeof ep.attachShadow === 'function') {
        const origAttachShadow = ep.attachShadow;
        const callFn = Function.prototype.call.bind(Function.prototype.call);
        const onShadowPlay = e => { if (e && e.target instanceof HTMLMediaElement) onLateEl(e.target); };
        const addEl = EventTarget.prototype.addEventListener;
        const wrappedAttachShadow = ({
          attachShadow(init) {
            const sr = arguments.length ? callFn(origAttachShadow, this, init) : callFn(origAttachShadow, this);
            try { if (sr) callFn(addEl, sr, 'play', onShadowPlay, true); } catch (e) {}
            return sr;
          }
        }).attachShadow;
        Object.defineProperty(ep, 'attachShadow', { configurable: true, writable: true, value: wrappedAttachShadow });
      }
    } catch (e) {}
    try {
      const OrigAudio = window.Audio;
      if (typeof OrigAudio === 'function') {
        Object.defineProperty(window, 'Audio', { configurable: true, writable: true, value: new Proxy(OrigAudio, {
          construct(target, args, newTarget) {
            const el = Reflect.construct(target, args, newTarget);
            try {
              const onDetachedPlay = () => {
                try { el.removeEventListener('play', onDetachedPlay, true); } catch (e) {}
                onLateEl(el);
              };
              el.addEventListener('play', onDetachedPlay, true);
            } catch (e) {}
            return el;
          }
        }) });
      }
    } catch (e) {}
  }
  if (!(fromKeeper && nativeMediaHook)) {
    try {
      const proto = window.HTMLMediaElement && HTMLMediaElement.prototype;
      if (proto && typeof proto.play === 'function') {
        const play = proto.play;
        Object.defineProperty(proto, 'play', { configurable: true, writable: true, value: new Proxy(play, {
          apply(target, self, args) {
            try {
              if (self instanceof HTMLMediaElement && !(self.isConnected && self.getRootNode() === document)) {
                // Played out of the page, after it was in it (a player taken out, then played on its own): one made in
                // script now, not one taken away.
                if (!self.isConnected) wasConnected.delete(self);
                hear(self);
              }
            } catch (e) {}
            const r = Reflect.apply(target, self, args);
            schedule();
            return r;
          }
        }) });
      }
    } catch (e) {}
  }
  // The page's action handlers, as it sets and removes them; and its metadata, when it's set. Wrapped on
  // `navigator.mediaSession` itself (what the page asks of that object didn't go through a wrap of the interface's
  // prototype alone: E2E), and on the prototype for a session object reached another way. Looked at again
  // later too: the context is new when this first runs.
  let setProxy = null, metaProxy = null, sessionObject = null, sessionSet = null;
  const wrapSession = () => {
    try {
      const MS = window.MediaSession && MediaSession.prototype;
      if (!MS || typeof MS.setActionHandler !== 'function') return;
      if (MS.setActionHandler !== setProxy) {
        setProxy = new Proxy(MS.setActionHandler, {
          apply(target, self, args) {
            const r = Reflect.apply(target, self, args);  // throws for an action it doesn't know: nothing kept then
            try {
              if (typeof args[1] === 'function') handlers.set(String(args[0]), args[1]);
              else handlers.delete(String(args[0]));
              schedule();
            } catch (e) {}
            return r;
          }
        });
        Object.defineProperty(MS, 'setActionHandler', { configurable: true, writable: true, value: setProxy });
      }
      const meta = Object.getOwnPropertyDescriptor(MS, 'metadata');
      if (meta && meta.get && meta.set && meta.configurable && meta.set !== metaProxy) {
        metaProxy = new Proxy(meta.set, {
          apply(target, self, args) {
            const r = Reflect.apply(target, self, args);
            schedule();
            return r;
          }
        });
        Object.defineProperty(MS, 'metadata', { configurable: true, enumerable: meta.enumerable, get: meta.get, set: metaProxy });
      }
      const ms = navigator.mediaSession;
      if (ms && (ms !== sessionObject || sessionSet !== setProxy)) {
        Object.defineProperty(ms, 'setActionHandler', { configurable: true, writable: true, value: setProxy });
        sessionSet = setProxy;
        const own = Object.getOwnPropertyDescriptor(MS, 'metadata');
        if (own && own.get && own.set) {
          Object.defineProperty(ms, 'metadata', { configurable: true, enumerable: true, get: own.get, set: own.set });
        }
        sessionObject = ms;  // kept: the same object answers the page
      }
    } catch (e) {}
  };
  wrapSession();
  queueMicrotask(wrapSession);
  setTimeout(wrapSession, 0);
  window.addEventListener('pagehide', () => {
    if ((last && last !== '00000') || lastSession) { last = '00000'; lastSession = ''; report('00000', ''); }
  });
  // Back from the back/forward cache: reported as gone when it left, so said again as it is.
  window.addEventListener('pageshow', e => { if (e.persisted) { last = ''; schedule(); } });
  // The player card's buttons. The page's own handler when it took one (called as the browser calls it); else the
  // element the session follows. Next and previous exist only as the page's handlers.
  const act = (name, fallback) => {
    const h = handlers.get(name);
    if (h) { try { h({ action: name }); } catch (e) {} return; }
    if (fallback) { try { const r = fallback(); if (r && r.catch) r.catch(() => {}); } catch (e) {} }
  };
  if (triggerEl) {
    if (triggerEl.error) onError({ target: triggerEl });
    onLateEl(triggerEl);
  }
  const actFn = (action, id) => {
    // WebKit routing's flag of now ("dew.drmwatch", for every document of the frame): hooks in on, silent off.
    if (action === 'drmwatch') { drmWatch = id === '1'; if (drmWatch) installDrm(); return; }
    if (id !== docId) return;
    if (action === 'play') act('play', current && (() => current.play()));
    else if (action === 'pause') act('pause', current && (() => current.pause()));
    else if (action === 'next') act('nexttrack', null);
    else if (action === 'previous') act('previoustrack', null);
    soon();
    schedule();
  };
  const onRmksaResult = (ks, ok) => {
    if (!drmWatch) return;
    if (ok) {
      if (protectedKS(ks)) granted = true;
    } else if (protectedKS(ks) && !refusalTold) {
      refused = refused || ks;
      watchMedia();
    }
  };
  return [actFn, onLateEl, tapAudioDest, hookKeySession, onRmksaResult];
}))JS";

// theme-color (media-aware), computed page background and MIME type for the "Magic" theme, the width of a scrollbar in
// CSS px (left out of the top bar band's measurement; negative when it's on the left; fixed under a resize, so resizing
// alone reports nothing), and where the page's top stands. The page's top color is the top of the document,
// measured by the engine only once the page has settled there; this observer says when that is. Scrolled
// from its top, it says what's under the top bar instead (see `underBar`).
// Report: [theme, background, MIME, gutter, at top "1"/"0", settled "1"/"0", top signature, reusable "1"/"0", kind,
// key of what's under the bar, background is the page's own "1" / the default canvas "0", color under the bar, the
// canvas color as numeric sRGB (what the page's edge shows where nothing else paints)]. kind
// "report": the state above, sent when it changes. kind "dirty": something at the page's top just changed (a capture
// under way must not be used); a "report" follows within 250 ms.
const char kColorObserver[] = R"JS((function (report, immediate) {
  // This document's id, in every report: the engine binds the first one it takes after a load start and drops reports
  // of any other document (a page just left can report after the next one's load start).
  const docId = Math.random().toString(36).slice(2, 10) + Date.now().toString(36);
  let ctx = null, last = null, timer = 0, slowTimer = 0, atTop = true, scrolling = false, lastScroll = 0, settleTimer = 0, dirtySent = false;
  let forced = false;  // a "dirty" went out: the next report is sent even if nothing it carries changed
  let unchangedChecks = 0;  // dry checks since the last sent report (skips no-op extension data-* writes on html/body)
  // Scrolled from the top, what's under the bar: the key of what's at its edge (its color, or what styles can't tell)
  // and its color once that's 24 px below too ('' when not); the elements painting it. At the top, the key of what's
  // there (the engine keeps the one its accepted capture was taken with, and matches it).
  let underKey = '', underColor = '', underEls = [], underAnc = new Set(), topKey = '', lastProbe = -1e9, probeQueued = false;
  // Elements under the page's top edge (not html / body / page-sized wrappers): changes inside them change the top.
  let contributors = [];
  // All elements walked at the top edge (including page-sized wrappers): their own attribute changes can restyle the top.
  let topAncestors = new Set();
  // Scrollers whose position moves the page's top: the document (viewport or a viewport-sized body) and inner
  // scrollers covering the top of the viewport (app shells scrolling in a full-window element).
  let scrollers = new WeakMap();
  const owners = new Set();
  // Spans the top of the viewport (not moved off it) over most of it, and scrolls.
  const coversTop = el => {
    const r = el.getBoundingClientRect();
    return r.top <= 1 && r.bottom >= innerHeight * 0.8 && r.left <= 1 && r.right >= innerWidth * 0.8 &&
      el.scrollHeight > el.clientHeight + 1;
  };
  // ...and holds what's under the top edge now.
  const classify = el => {
    const hit = deepHit(innerWidth / 2, 1);
    for (let n = hit; n; n = composedParent(n)) if (n === el) return coversTop(el);
    return false;
  };
  // The page's layout may have changed: other scrollers are classified again on their next scroll; tracked ones keep
  // their place (their offset is what says where the top is) unless they no longer move the page's top.
  const revalidate = () => {
    scrollers = new WeakMap();
    // A tracked scroller stays while it is still in place, even under an overlay covering the top for a while.
    for (const el of owners) {
      if (!el.isConnected || !coversTop(el)) owners.delete(el);
      else scrollers.set(el, true);
    }
    // And scrollers holding what's under the top edge now are found from there (one not scrolled since a reload, or
    // back from under an overlay).
    for (let el = deepHit(innerWidth / 2, 1); el && el !== document.body && el !== document.documentElement;
         el = composedParent(el)) {
      if (!owners.has(el) && el.scrollHeight > el.clientHeight + 1 && /auto|scroll|overlay/.test(getComputedStyle(el).overflowY) &&
          coversTop(el)) {
        owners.add(el);
        scrollers.set(el, true);
      }
    }
  };
  const covers = el => {
    let c = scrollers.get(el);
    if (c === undefined) {
      c = classify(el);
      scrollers.set(el, c);
      if (c) owners.add(el);
    }
    return c;
  };
  const relevantScroll = t => t === document || t === document.documentElement || t === document.body ||
    (t instanceof Element && covers(t));
  // Within 2 CSS px of the scroll origin (a fling can rest at 1 px), for every scroller that moves the top.
  const near = v => Math.abs(v) <= 2;
  const isAtTop = () => {
    if (!near(scrollY) || (document.body && !near(document.body.scrollTop))) return false;
    for (const el of owners) {
      if (!el.isConnected) { owners.delete(el); continue; }
      if (!near(el.scrollTop)) return false;
    }
    return true;
  };
  const offsets = () => {
    let o = scrollY + ',' + (document.body ? document.body.scrollTop : 0);
    for (const el of owners) o += ',' + el.scrollTop;
    return o;
  };
  // An HTML element, in an SVG or XML document too (`createElement` there makes one with no style, no canvas).
  const html = name => document.createElementNS('http://www.w3.org/1999/xhtml', name);
  const toHex = (r, g, b) => '#' + ((1 << 24) | (r << 16) | (g << 8) | b).toString(16).slice(1);
  // Normalize CSS colors without creating a default 300x150 GPU-accelerated Canvas2D surface per tab.
  // Computed backgroundColor is almost always rgb()/rgba() and theme-color is usually #hex/rgb(); rare forms
  // (named colors, hsl(), oklch()) fall back to a 1x1 software-backed canvas.
  const norm = c => {
    if (!c) return '';
    const s = String(c).trim();
    const m = /^rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*([\d.]+))?\s*\)$/.exec(s);
    if (m) {
      const r = +m[1], g = +m[2], b = +m[3];
      if (r <= 255 && g <= 255 && b <= 255) {
        if (m[4] === undefined) return toHex(r, g, b);
        const a = +m[4];
        if (a >= 1) return toHex(r, g, b);
        if (a >= 0) return 'rgba(' + r + ', ' + g + ', ' + b + ', ' + a + ')';
      }
    }
    if (/^#[0-9a-f]{6}$/i.test(s)) return s.toLowerCase();
    if (/^#[0-9a-f]{3}$/i.test(s)) {
      const l = s.toLowerCase();
      return '#' + l[1] + l[1] + l[2] + l[2] + l[3] + l[3];
    }
    if (!ctx) {
      const surface = html('canvas');
      surface.width = surface.height = 1;
      ctx = surface.getContext('2d', { willReadFrequently: true });
    }
    if (!ctx) return '';
    ctx.fillStyle = '#000000'; ctx.fillStyle = s; return String(ctx.fillStyle);
  };
  const theme = () => {
    for (const m of document.querySelectorAll('meta[name="theme-color" i]')) {
      const media = m.getAttribute('media');
      if (!media || matchMedia(media).matches) return norm(m.getAttribute('content'));
    }
    return '';
  };
  let bgOwn = false;  // the background `bg` returned is the page's own (not the default canvas)
  const bg = () => {
    bgOwn = true;
    for (const el of [document.body, document.documentElement]) {
      if (!el) continue;
      const c = getComputedStyle(el).backgroundColor;
      if (c && c !== 'rgba(0, 0, 0, 0)' && c !== 'transparent') return norm(c);
    }
    bgOwn = false;
    // No background of its own: the default canvas (white; Chromium's dark canvas for a dark-scheme page), like
    // WebKit's underPageBackgroundColor, rather than none (the Magic theme then kept the previous page's color). The
    // canvas of the root's used color-scheme (`canvasBase`): a page that is `color-scheme: dark` on a light Mac paints
    // the dark canvas, which a test of the Mac's preference alone called white.
    const root = document.documentElement;
    if (!root) return '#ffffff';
    return norm('rgb(' + canvasBase(getComputedStyle(root).colorScheme).join(', ') + ')') || '#ffffff';
  };
  // The canvas: what the page's edge shows where nothing else paints (a strip the page grows by shows it until Chromium
  // paints it there). The root's background color, else body's when the root paints no background at all (no color,
  // no image: only then does CSS propagate body's), over the default canvas; as "rgb(r, g, b)" (oklch / color() read
  // back in sRGB by `rgba`). Not `bg` (Magic's): a narrower or translucent body over a dark root isn't what's at the
  // edge, and the default canvas follows the root's used color-scheme, not only the system's preference.
  const canvas = () => {
    const root = document.documentElement, body = document.body;
    if (!root) return '';
    const rs = getComputedStyle(root);
    let c = rgba(rs.backgroundColor);
    if (c[3] === 0 && rs.backgroundImage === 'none' && body) c = rgba(getComputedStyle(body).backgroundColor);
    if (c[3] >= 1) return 'rgb(' + Math.round(c[0]) + ', ' + Math.round(c[1]) + ', ' + Math.round(c[2]) + ')';
    const base = canvasBase(rs.colorScheme);
    const mix = i => Math.round(c[i] * c[3] + base[i] * (1 - c[3]));
    return 'rgb(' + mix(0) + ', ' + mix(1) + ', ' + mix(2) + ')';
  };
  // The default canvas color for the root's used color-scheme (`color-scheme: dark` is dark under a light system
  // preference; `light dark` follows the preference): the CSS system color Canvas as an element inheriting the root's
  // scheme resolves it, read once per scheme and preference from a probe that's added and removed before any paint.
  // A page's own MutationObserver on the root sees that one addition and removal each time.
  let canvasBaseKey = null, canvasBaseValue = [255, 255, 255];
  const canvasBase = scheme => {
    const key = scheme + '|' + matchMedia('(prefers-color-scheme: dark)').matches;
    if (key === canvasBaseKey) return canvasBaseValue;
    // An element of its own name, its style inline and !important: no page rule reaches it (`html > div`, `*` with
    // !important); `all: initial` first undoes whatever it would inherit, then the scheme comes back from the root.
    const probe = html('dew-probe');
    probe.style.cssText = 'all: initial !important; display: block !important; position: absolute !important; ' +
      'width: 0 !important; height: 0 !important; background: Canvas !important; color-scheme: inherit !important; ' +
      'forced-color-adjust: none !important';
    document.documentElement.appendChild(probe);
    const v = rgba(getComputedStyle(probe).backgroundColor);
    probe.remove();
    canvasBaseKey = key;
    canvasBaseValue = v[3] > 0 ? [v[0], v[1], v[2]] : [255, 255, 255];
    return canvasBaseValue;
  };
  // The document can scroll with a scrollbar along the page's edge: the viewport (not hidden), or a viewport-wide body.
  const overlayScrollbar = () => {
    const root = document.documentElement, body = document.body;
    const rs = getComputedStyle(root);
    if (rs.scrollbarWidth === 'none') return false;
    if (!/hidden|clip/.test(rs.overflowY) && (document.scrollingElement || root).scrollHeight > innerHeight + 1) return true;
    if (!body) return false;
    const bs = getComputedStyle(body);
    return bs.scrollbarWidth !== 'none' && /auto|scroll|overlay/.test(bs.overflowY) && body.scrollHeight > body.clientHeight + 1 &&
      body.clientWidth >= innerWidth - 20;
  };
  const gutter = () => {
    const root = document.documentElement;
    if (!root || !innerWidth) return 0;
    let g = Math.max(0, innerWidth - root.clientWidth);
    // An overlay scrollbar takes no room but shows over the page's edge for a moment after each scroll (also at the top,
    // when the page is sampled again): left out too where one can show.
    if (!g && overlayScrollbar()) g = 16;
    return getComputedStyle(root).direction === 'rtl' ? -g : g;
  };
  const hash = str => {
    let h = 5381;
    for (let i = 0; i < str.length; i++) h = (h * 33) ^ str.charCodeAt(i);
    return (h >>> 0).toString(16) + ':' + str.length;
  };
  // A computed CSS color as [r, g, b (0...255), alpha], parsed once (a page uses a handful).
  const parsed = new Map();
  let pixel = null;
  const rgba = c => {
    let v = parsed.get(c);
    if (v) return v;
    const fn = /^rgba?\(([\d.]+), *([\d.]+), *([\d.]+)(?:, *([\d.]+))?\)$/.exec(c);
    if (fn) v = [+fn[1], +fn[2], +fn[3], fn[4] === undefined ? 1 : +fn[4]];
    else {
      // Another color space (oklch, color()): drawn once and read back in sRGB.
      v = [0, 0, 0, 0];
      try {
        if (!pixel) {
          const surface = html('canvas');
          surface.width = surface.height = 1;
          pixel = surface.getContext('2d', { willReadFrequently: true });
        }
        if (c && c !== 'transparent' && pixel) {
          pixel.clearRect(0, 0, 1, 1);
          pixel.fillStyle = '#0000';
          pixel.fillStyle = c;
          pixel.fillRect(0, 0, 1, 1);
          const d = pixel.getImageData(0, 0, 1, 1).data;
          v = [d[0], d[1], d[2], d[3] / 255];
        }
      } catch (e) {}  // no canvas to draw on: unknown (transparent)
    }
    if (parsed.size > 256) parsed.clear();
    parsed.set(c, v);
    return v;
  };
  // Open shadow roots met under the bar: their changes reach no document observer, so they are observed too (`watch` is
  // set once the observer exists). `watchedShadows` lets `mo` skip `getRootNode()` when no shadow root is watched.
  const Ref = typeof WeakRef === 'function' ? WeakRef : null;
  const watched = new WeakSet();
  const watchedRefs = [];
  let watchedShadows = 0;
  let lastTheme = '', pendingVisibleSend = false, pendingForcedSend = false;
  let watch = () => {};
  let attachMO = () => {}, disconnectMO = () => {}, pauseMO = () => {};
  // Elements under a point, topmost first, open shadow trees' own elements before their hosts.
  const layersAt = (root, x, y, out, dry) => {
    for (const el of root.elementsFromPoint(x, y)) {
      if (el.getRootNode() !== root) continue;
      if (el.shadowRoot) { if (!dry) watch(el.shadowRoot); layersAt(el.shadowRoot, x, y, out, dry); }
      out.push(el);
    }
    return out;
  };
  // A key for what styles can't tell, naming the very element (two banners with the same classes differ).
  const ids = new WeakMap();
  let nextId = 0;
  const unknownKey = (el, s) => {
    let id = ids.get(el);
    if (!id) ids.set(el, id = ++nextId);
    return '?' + id + ' ' + (el.currentSrc || el.getAttribute('src') || '') + ' ' + (s ? s.backgroundImage : '');
  };
  // An element's generated content as a layer over it at a point: {color: [r, g, b, alpha], z} (its z-index, 0 for
  // auto), null when it paints nothing there (none, hidden, no background, small like a divider or an underline, or
  // elsewhere), 'unknown' when what or where it paints can't be told from styles (an image, a transform, a clip, below
  // its element, in the page's flow, an unusual containing block).
  const pseudoLayer = (el, s, pseudo, x, y) => {
    const p = getComputedStyle(el, pseudo);
    if (p.content === 'none' || p.content === 'normal' || p.display === 'none' || p.visibility !== 'visible' || !(+p.opacity > 0)) return null;
    const c = rgba(p.backgroundColor);
    const backdrop = p.backdropFilter && p.backdropFilter !== 'none';  // paints even without a background
    if (!(c[3] > 0) && p.backgroundImage === 'none' && !backdrop) return null;
    const px = v => /px$/.test(v) ? parseFloat(v) : NaN;
    const w = px(p.width), h = px(p.height);
    if (w < innerWidth / 4 || h < 24) return null;
    const z = p.zIndex === 'auto' ? 0 : +p.zIndex;
    if (p.backgroundImage !== 'none' || p.filter !== 'none' || p.mixBlendMode !== 'normal' || p.transform !== 'none' ||
        p.translate !== 'none' || p.scale !== 'none' || p.rotate !== 'none' || p.clipPath !== 'none' || z < 0) return 'unknown';
    // Placed over its element (absolutely, in the element itself: its padding box) or over the window (fixed, unless
    // the element makes itself the containing block).
    const fixed = p.position === 'fixed';
    if (fixed ? s.transform !== 'none' || s.filter !== 'none' || s.perspective !== 'none' || /paint|layout|strict|content/.test(s.contain) ||
                /transform|filter|perspective/.test(s.willChange)
              : p.position !== 'absolute' || s.position === 'static') return 'unknown';
    let cb = { left: 0, top: 0, right: innerWidth, bottom: innerHeight };
    if (!fixed) {
      const r = el.getBoundingClientRect();
      cb = { left: r.left + px(s.borderLeftWidth), top: r.top + px(s.borderTopWidth), right: r.right - px(s.borderRightWidth),
             bottom: r.bottom - px(s.borderBottomWidth) };
    }
    let left = cb.left + px(p.left) + px(p.marginLeft), top = cb.top + px(p.top) + px(p.marginTop);
    if (isNaN(left)) left = cb.right - px(p.right) - px(p.marginRight) - w;
    if (isNaN(top)) top = cb.bottom - px(p.bottom) - px(p.marginBottom) - h;
    if ([w, h, left, top].some(isNaN)) return 'unknown';
    if (!(left <= x && x < left + w && top <= y && y < top + h)) return null;
    // A backdrop blur keeps the color of what's behind it (read approximately); other backdrop filters change it.
    if (backdrop && !/^blur\([^()]*\)$/.test(p.backdropFilter)) return 'unknown';
    return { color: [c[0], c[1], c[2], c[3] * +p.opacity], z, approx: backdrop };
  };
  // The parent it's painted inside: through slots and shadow roots.
  const composedParent = n => n.assignedSlot || (n.parentNode instanceof ShadowRoot ? n.parentNode.host : n.parentElement);
  // The element under a point, inside open shadow trees too (the document's hit is a web component's host).
  const deepHit = (x, y, dry) => {
    let hit = document.elementFromPoint(x, y);
    while (hit && hit.shadowRoot) {
      if (!dry) watch(hit.shadowRoot);
      const inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit || inner.getRootNode() !== hit.shadowRoot) break;
      hit = inner;
    }
    return hit;
  };
  // Body's box holds the point: a hit of nothing but the root there means the point is off the page's content (a
  // rubber-band's overscroll, a scrollbar shown over it), not the canvas showing.
  const inBody = (x, y) => {
    const b = document.body && document.body.getBoundingClientRect();
    return !!b && b.left <= x && x < b.right && b.top <= y && y < b.bottom;
  };
  // ...believed for 2 s from the first such hit at that point (an overscroll's bounce, a scrollbar's fade): past that the
  // root really is what's there (a body clipped or not hit-testable there) and is read as such.
  const staleSince = new Map();
  const rootOnly = (hitRootOnly, x, y, dry) => {
    const point = Math.round(x) + ',' + y;
    if (!hitRootOnly || !inBody(x, y)) { if (!dry) staleSince.delete(point); return false; }
    const now = performance.now();
    if (!staleSince.has(point)) {
      if (dry) return true;
      if (staleSince.size > 32) staleSince.clear();
      staleSince.set(point, now);
    }
    return now - staleSince.get(point) < 2000;
  };
  // A background image that is one gradient whose color stops are all close and equally opaque (a subtle shade, a
  // vignette): its average [r, g, b, alpha]; null for images, several layers, varying transparency, or gradients
  // spanning colors (Slack's header), which styles can't tell at a point. Parsed once per value.
  const shades = new Map();
  const gradientColor = img => {
    let v = shades.get(img);
    if (v !== undefined) return v;
    v = null;
    if ((img.match(/gradient\(/g) || []).length === 1 && /^(repeating-)?(linear|radial|conic)-gradient\(.*\)$/.test(img) &&
        !/url\(|image-set|element\(|cross-fade|paint\(/.test(img)) {
      const stops = (img.match(/(?:rgba?|hsla?|oklab|oklch|lab|lch|color)\([^()]*\)|#[0-9a-fA-F]{3,8}\b/g) || []).map(rgba);
      if (stops.length) {
        const lo = [255, 255, 255, 1], hi = [0, 0, 0, 0];
        let r = 0, g = 0, b = 0;
        for (const c of stops) {
          for (let i = 0; i < 4; i++) { lo[i] = Math.min(lo[i], c[i]); hi[i] = Math.max(hi[i], c[i]); }
          r += c[0]; g += c[1]; b += c[2];
        }
        if ([0, 1, 2].every(i => hi[i] - lo[i] <= 48) && hi[3] - lo[3] <= 0.02) {
          v = [r / stops.length, g / stops.length, b / stops.length, (lo[3] + hi[3]) / 2];
        }
      }
    }
    if (shades.size > 128) shades.clear();
    shades.set(img, v);
    return v;
  };
  // An element's background image fills its box at the point: not clipped to its text, not blended, and sized to the box
  // or repeated without gaps both ways (not along one edge, `repeat-x`, nor spaced out).
  const fills = s => !/text/.test(s.backgroundClip) && (s.backgroundBlendMode || 'normal').split(',').every(m => m.trim() === 'normal') &&
    (/^(auto|cover)( auto)?$|^100% 100%$/.test(s.backgroundSize) || /^(repeat|round)( (repeat|round))?$/.test(s.backgroundRepeat));
  const opaque = 0.998;
  // At least this much covered by what's read, what's under it that can't be read changes the color by 15 % at most:
  // the reading stands for the point (a 90 % header over a hero image).
  const mostly = 0.85;
  // The color the page's backgrounds paint at a point, from its styles: {color: '#rrggbb', key} or, where styles can't
  // tell (an image, a gradient spanning colors, a frame, a filter, blending, a group's opacity), {color: '', key}
  // naming what's there. Small elements (a button, an avatar, a divider) are looked through. Approximations (a subtle
  // gradient's average, a backdrop blur read as what's behind it, what's under a mostly opaque cover) are keyed by the
  // elements read that way, so they never match an exact color.
  const paintAt = (x, y, els, dry, anc) => {
    const root = document.documentElement, body = document.body;
    const layers = layersAt(document, x, y, [], dry);
    // Nothing but the root where body's box is: the point is off the page's content (a rubber-band's overscroll, a
    // scrollbar shown over it): no reading.
    if (rootOnly(!layers.some(el => el !== root), x, y, dry)) return { color: '', key: '', stale: true };
    if (anc) { anc.add(root); if (body) anc.add(body); }
    // The canvas takes the root's background, else body's (body then paints none of its own).
    const rootStyle = getComputedStyle(root);
    const rootPaints = rgba(rootStyle.backgroundColor)[3] > 0 || rootStyle.backgroundImage !== 'none';
    let r = 0, g = 0, b = 0, a = 0;
    const add = (c, alpha) => { const f = (1 - a) * alpha; r += f * c[0]; g += f * c[1]; b += f * c[2]; a += f; };
    const approx = [];
    const hex = (cr, cg, cb) => '#' + [cr, cg, cb].map(v => Math.min(255, Math.round(v)).toString(16).padStart(2, '0')).join('');
    const result = () => {
      const color = hex(r, g, b);
      return { color, key: approx.length ? '~' + approx.join('|') + '|' + color : color };
    };
    // What can't be read: unknown, unless what's read already mostly covers it.
    const cover = key => {
      approx.push(key);
      r /= a; g /= a; b /= a; a = 1;
      return result();
    };
    const unknown = (el, s) => a >= mostly ? cover(unknownKey(el, s)) : { color: '', key: unknownKey(el, s) };
    // What an element is painted inside: 0 when invisible, -1 when that changes how it's painted (a group's opacity,
    // which applies to the group as a whole; a filter; blending).
    const groups = new Map();
    const group = el => {
      const p = composedParent(el);
      if (!p) return 1;
      let v = groups.get(p);
      if (v === undefined) {
        const s = getComputedStyle(p), up = group(p), o = +s.opacity;
        v = up === 0 || o === 0 ? 0 : up < 0 || o < 1 || s.filter !== 'none' || s.mixBlendMode !== 'normal' ? -1 : 1;
        groups.set(p, v);
      }
      return v;
    };
    // An element's generated content over it, in stacking order (::after over ::before at the same z-index): false
    // when it can't be read (or, with the element's own opacity, would need it applied to the two together).
    const pseudos = (el, s, own) => {
      const found = [];
      for (const pseudo of ['::after', '::before']) {
        const l = pseudoLayer(el, s, pseudo, x, y);
        if (l === 'unknown') return false;
        if (l) found.push(l);
      }
      if (found.length && own < 1) return false;
      found.sort((p, q) => q.z - p.z);
      for (const l of found) {
        if (l.approx && a < opaque) approx.push(unknownKey(el, s) + ':' + l.z);
        if (a < opaque && l.color[3] > 0) add(l.color, l.color[3]);
      }
      return true;
    };
    for (const el of layers) {
      if (el === root) continue;  // the canvas's, below
      const box = el.getBoundingClientRect();
      if (box.width < innerWidth / 4 || box.height < 24) continue;
      if (anc) anc.add(el);
      const s = getComputedStyle(el), g0 = group(el), own = +s.opacity;
      if (g0 === 0 || own === 0) continue;  // invisible
      if (g0 < 0) return unknown(el, s);
      if (el === body && !rootPaints) {  // its background is the canvas's (below); its generated content is here
        if (!pseudos(el, s, own)) return unknown(el, s);
        if (a >= opaque) break;
        continue;
      }
      const blur = s.backdropFilter && s.backdropFilter !== 'none';
      if (/^(IMG|PICTURE|VIDEO|CANVAS|IFRAME|EMBED|OBJECT|svg)$/.test(el.tagName) || s.filter !== 'none' || s.mixBlendMode !== 'normal' ||
          (blur && !/^blur\([^()]*\)$/.test(s.backdropFilter)) || !pseudos(el, s, own)) return unknown(el, s);
      // Its own background (a background image over its color), unless clipped to its text (the glyphs': looked
      // through). A backdrop blur keeps the color of what's behind it: read as that, approximately.
      if (!/text/.test(s.backgroundClip)) {
        // The image over the color first, the element's opacity once on the two together.
        let c = rgba(s.backgroundColor);
        if (s.backgroundImage !== 'none') {
          const shade = gradientColor(s.backgroundImage);
          if (!shade || !fills(s)) return unknown(el, s);
          approx.push(unknownKey(el, s));
          const k = shade[3] + c[3] * (1 - shade[3]);
          if (k > 0) c = [0, 1, 2].map(i => (shade[i] * shade[3] + c[i] * c[3] * (1 - shade[3])) / k).concat(k);
        }
        const alpha = c[3] * own;
        if (alpha > 0 && a < opaque) {
          if (els && box.height < innerHeight / 2) els.push(el);
          add(c, alpha);
        }
      }
      if (blur && a < opaque) approx.push(unknownKey(el, s));
      if (a >= opaque) break;
    }
    if (a < opaque) {
      // The canvas: the propagated background (body's opacity and filters are its content's, not the canvas's).
      // Showing through to the window's default background (which pages don't set): not read, unless what's over it
      // mostly covers it.
      const own = rootPaints ? root : body;
      if (own) {
        const s = own === root ? rootStyle : getComputedStyle(own);
        if (own === root && !pseudos(own, s, 1)) return unknown(own, s);
        if (s.backgroundImage !== 'none') {
          const shade = gradientColor(s.backgroundImage);
          if (!shade || !fills(s)) return unknown(own, s);
          approx.push(unknownKey(own, s));
          if (shade[3] > 0) add(shade, shade[3]);
        }
        const c = rgba(s.backgroundColor);
        if (c[3] > 0) add(c, c[3]);
      }
      if (a < opaque) return a >= mostly ? cover('canvas') : { color: '', key: '', canvas: true };  // the latter matches nothing
    }
    return result();
  };
  // What's under the top bar while the page is scrolled from its top, from the page's layout and styles, never its
  // pixels: the window's default background (a rubber-band's overscroll, a page that sets none) is never read, and text
  // crossing under the bar doesn't count. Read near the page's trailing edge, 32 px in (clear of a classic scrollbar and
  // of the overlay one shown while scrolling, which hit-tests as the scroller), where the page's background shows rather
  // than its content (cards, a centered column). [key, color]: the key of what's at the bar's edge (the engine matches
  // it against its accepted capture's: a header still in view, a sticky one, keeps the measured look, gradients
  // included); its color once it's 24 px below too (a gap between cards, a thin strip, the last bit of a section leaving
  // keep the look), '' when not or unknown (an image, a gradient: the look shown stays).
  const probeX = () => {
    const root = document.documentElement;
    let classic = Math.max(0, innerWidth - root.clientWidth);
    for (const el of owners) {  // an app shell's own classic scrollbar along the window's edge
      if (el.isConnected && el.getBoundingClientRect().right >= innerWidth - 1) classic = Math.max(classic, el.offsetWidth - el.clientWidth);
    }
    return innerWidth < 96 ? innerWidth / 2 : innerWidth - 32 - (getComputedStyle(root).direction === 'rtl' ? 0 : Math.min(classic, 64));
  };
  // Two readings within a few shades of each other.
  const alike = (p, q) => !!p && !!q && [1, 3, 5].every(i => Math.abs(parseInt(p.slice(i, i + 2), 16) - parseInt(q.slice(i, i + 2), 16)) <= 12);
  const underBar = () => {
    lastProbe = performance.now();
    if (!document.documentElement || !document.body || !innerWidth) { underEls = []; underAnc = new Set(); return ['', '']; }
    const x = probeX(), els = [], anc = new Set();
    const edge = paintAt(x, 2, els, false, anc);
    if (edge.stale) return [underKey, underColor];  // no reading: what's reported stands
    let color = '';
    if (edge.color) {
      const below = paintAt(x, 26, els, false, anc);
      if (below.stale) return [underKey, underColor];
      // Exactly the same, or within a few shades for an approximate reading (a blurred header over changing content);
      // a gap between cards, a shade off its page, doesn't count.
      if (below.color === edge.color || (edge.key[0] === '~' && alike(below.color, edge.color))) color = edge.color;
    }
    underEls = els;
    underAnc = anc;
    return [edge.key, color];
  };
  // Scrolling from the top: looked at again at most every 100 ms, just after a frame is drawn (its layout is fresh, so
  // reading it adds no layout work), and reported when it changes.
  const probeSoon = () => {
    if (probeQueued) return;
    probeQueued = true;
    setTimeout(() => requestAnimationFrame(() => setTimeout(() => {
      probeQueued = false;
      if (atTop) return;
      if (performance.now() - lastProbe < 100) { probeSoon(); return; }  // read meanwhile: this one waits its turn
      const u = underBar();
      if (u[0] !== underKey || u[1] !== underColor) send(u);
      else { contributors = underEls; topAncestors = underAnc; }
    })), Math.max(0, 100 - (performance.now() - lastProbe)));
  };
  // `pre`: what's under the bar, just read (by `probeSoon`). `dry`: read-only check whether the top still matches `last`.
  const send = (pre, dry) => {
    if (!dry) {
      if (timer) { clearTimeout(timer); timer = 0; }
      if (slowTimer) { clearTimeout(slowTimer); slowTimer = 0; }
      pendingVisibleSend = false;
      dirtySent = false;
      revalidate();  // before deciding where the top is: a scroller that no longer moves it doesn't count
      atTop = isAtTop();
      if (!scrolling) attachMO();
    } else if (!isAtTop()) {
      return false;
    }
    // What's under the page's top edge, compared instead of sending every DOM mutation (feeds and clocks can change all
    // the time): only once settled at the top; scrolling or away, it isn't the page's top. Reusable: nothing there that
    // can change its pixels without changing these styles (images, video, canvas, frames, SVG, animations, blending).
    const top = [], found = [];
    const ancestors = new Set();
    let reusable = true;
    let stale = false;
    let topAnimated = false;
    let topTransition = false;
    let topHasSVG = false;
    // Cache per-element style/pseudo/box readings across the five hit-test chains (ancestors like html/body/header
    // are shared across all five points and cannot change while send() runs).
    const parts = new Map();
    const partOf = el => {
      let part = parts.get(el);
      if (part) return part;
      const s = getComputedStyle(el);
      const values = [el.tagName, el.getAttribute('src') || '', el.complete, el.naturalWidth, s.backgroundColor, s.backgroundImage,
        s.color, s.opacity, s.visibility, s.borderTopColor, s.borderTopWidth, s.filter, s.transform];
      const isSVG = el.tagName === 'svg' || el instanceof SVGElement;
      const hasTransition = !!(s.transitionDuration && !/^0m?s(?:,\s*0m?s)*$/.test(s.transitionDuration));
      let plain = !(/^(IMG|PICTURE|VIDEO|CANVAS|IFRAME|EMBED|OBJECT|svg)$/.test(el.tagName) || /url\(/.test(s.backgroundImage) ||
          (s.backdropFilter && s.backdropFilter !== 'none') || s.mixBlendMode !== 'normal');
      for (const pseudo of ['::before', '::after']) {
        const p = getComputedStyle(el, pseudo);
        if (p.content === 'none' || p.content === 'normal') continue;
        values.push(pseudo, p.content, p.display, p.visibility, p.position, p.top, p.left, p.right, p.bottom, p.width, p.height,
          p.marginTop, p.marginLeft, p.marginRight, p.marginBottom, p.translate, p.scale, p.rotate, p.transformOrigin,
          p.perspective, p.zIndex, p.clipPath,
          p.backgroundColor, p.backgroundImage, p.color, p.opacity, p.transform, p.filter, p.borderTopColor, p.borderTopWidth);
        if (/url\(/.test(p.backgroundImage) || p.animationName !== 'none' || /url\(/.test(p.content)) plain = false;
      }
      const small = el !== document.documentElement && el !== document.body && el.getBoundingClientRect().height < innerHeight / 2;
      part = { values, plain, small, isSVG, hasTransition, animated: undefined };
      parts.set(el, part);
      return part;
    };
    if (atTop && !scrolling) for (const fraction of [0.05, 0.25, 0.5, 0.75, 0.95]) {
      // What paints there, inside a web component too, and everything it's painted inside.
      const hit = deepHit(innerWidth * fraction, 1, dry);
      // Only the root under the top edge with body's box there: a rubber-band's overscroll or a scrollbar over it.
      if (rootOnly(hit === document.documentElement, innerWidth * fraction, 1, dry)) stale = true;
      if (hit && hit.getAnimations && hit.getAnimations({ subtree: true }).length) { reusable = false; topAnimated = true; }
      for (let el = hit; el; el = composedParent(el)) {
        ancestors.add(el);
        const part = partOf(el);
        for (const v of part.values) top.push(v);
        if (!part.plain) reusable = false;
        if (part.isSVG) topHasSVG = true;
        if (part.hasTransition) topTransition = true;
        // Any running animation on the way up (a page-sized wrapper's, body's) can repaint the top.
        if (el !== hit) {
          if (part.animated === undefined) part.animated = !!(el.getAnimations && el.getAnimations().length);
          if (part.animated) { reusable = false; topAnimated = true; }
        }
        if (part.small) found.push(el);
      }
    }
    // Settled at the top: the key of what's under the bar there (part of the signature: a header replaced by a lookalike
    // is measured again); '~' for the window's default background. Scrolled: what's under it now (its elements then
    // count as the top's for changes and hover).
    let curTopKey = topKey;
    if (atTop) {
      if (!dry) underKey = underColor = '';
      if (top.length && document.body && innerWidth) {
        const t = paintAt(probeX(), 2, undefined, dry);
        if (t.stale) stale = true;
        else curTopKey = t.canvas ? '~' : t.key;
        if (!dry) topKey = curTopKey;
        top.push('key', curTopKey);
      }
    } else if (!dry) {
      // At most one read every 100 ms (a later one is queued): a burst of changes doesn't repeat it.
      const u = Array.isArray(pre) ? pre : performance.now() - lastProbe >= 100 ? underBar() : (probeSoon(), [underKey, underColor]);
      underKey = u[0];
      underColor = u[1];
    }
    if (stale) reusable = false;
    if (!dry) {
      contributors = atTop ? found : underEls;
      topAncestors = atTop ? ancestors : underAnc;
    }
    const sig = top.length ? hash(top.join('|')) : '';
    // A stale reading (the page not under the point yet) isn't settled: nothing is captured until a fresh one.
    const prevBgOwn = bgOwn;
    const curTheme = theme();
    if (!dry) lastTheme = curTheme;
    const v = [curTheme, bg(), document.contentType || '', String(gutter()), atTop ? '1' : '0', scrolling || stale ? '0' : '1', sig,
      reusable ? '1' : '0'];
    const curBgOwn = bgOwn;
    if (dry) bgOwn = prevBgOwn;
    const key = atTop ? curTopKey : underKey;
    const curUnderColor = atTop ? '' : underColor;
    // The canvas color can't keep the report from going out ('': the engine keeps what it has).
    let edge = '';
    try { edge = canvas(); } catch (e) {}
    const k = v.join('|') + '|' + key + '|' + curBgOwn + '|' + curUnderColor + '|' + edge;
    if (dry) return k === last && reusable && !stale && !topAnimated && !topTransition && !topHasSVG;
    if (k !== last || forced) {
      last = k; forced = false; unchangedChecks = 0;
      report(...v, 'report', key, curBgOwn ? '1' : '0', curUnderColor, edge, docId);
    }
    if (stale) later(250);  // read again once the page is back under the point
  };
  const later = delay => {
    if (!timer) timer = setTimeout(send, typeof delay === 'number' ? delay : (document.readyState === 'complete' ? 100 : 250));
  };
  let belowTopParents = new WeakMap();
  // Something at the page's top changed: tell the engine at once (coalesced until the next report), report within 250 ms.
  const dirty = () => {
    belowTopParents = new WeakMap();
    later();
    if (dirtySent || !atTop || scrolling) return;
    dirtySent = true;
    forced = true;
    disconnectMO();
    report('', '', '', '', '', '', '', '', 'dirty', '', '', '', '', docId);
  };
  // The innermost element under the page's top edge containing `t` (null: none).
  const topOf = t => {
    let best = null;
    if (t) for (const el of contributors) if ((el === t || el.contains(t)) && (!best || best.contains(el))) best = el;
    return best;
  };
  const inTop = t => topOf(t) !== null;
  // A mutation that can restyle the page's top: inside the top's own elements, an attribute of html / body (theme
  // classes, data-theme), or a stylesheet coming, going or changing. A title, scripts or nodes added further down the
  // page (as pages do all the time while loading) are not.
  const isStyle = n => !!n && (n.localName === 'style' || n.nodeName === 'STYLE');
  const sheet = n => isStyle(n) || (n.nodeName === 'LINK' && /stylesheet/i.test(n.rel || ''));
  const themeMeta = n => n.nodeName === 'META' && /theme-color/i.test(n.name || '');
  const isProbe = n => n.localName === 'dew-probe';
  const onlyProbes = list => {
    for (let i = 0; i < list.length; i++) if (!isProbe(list[i])) return false;
    return true;
  };
  let holdsTopAsked = null, inTopAsked = null, topGoneAsked = null;
  const readBatch = () => { holdsTopAsked = inTopAsked = null; topGoneAsked = null; };
  const holdsTop = t => {
    holdsTopAsked = holdsTopAsked || new Map();
    let v = holdsTopAsked.get(t);
    if (v === undefined) holdsTopAsked.set(t, v = contributors.some(c => t.contains(c)));
    return v;
  };
  const inTopOnce = t => {
    inTopAsked = inTopAsked || new Map();
    let v = inTopAsked.get(t);
    if (v === undefined) inTopAsked.set(t, v = contributors.some(el => el === t || el.contains(t)));
    return v;
  };
  const topGone = () => {
    if (topGoneAsked === null) {
      topGoneAsked = false;
      for (const el of topAncestors) {
        if (!el.isConnected) { topGoneAsked = true; break; }
      }
      if (!topGoneAsked) topGoneAsked = contributors.some(c => !c.isConnected);
    }
    return topGoneAsked;
  };
  const relevantMutation = r => {
    const t = r.target;
    if (r.type === 'childList' && onlyProbes(r.addedNodes) && onlyProbes(r.removedNodes)) return false;
    if (sheet(t) || themeMeta(t) || (t.parentNode && sheet(t.parentNode))) return true;
    if (r.type === 'childList') {
      for (const n of r.addedNodes) {
        if (sheet(n) || themeMeta(n)) return true;
        // A new first element of body or of an element holding the top (a header put in place).
        if (n.nodeType === 1 && !n.previousElementSibling && (t === document.body || holdsTop(t))) return true;
      }
      for (const n of r.removedNodes) if (sheet(n) || themeMeta(n)) return true;
      // An element of the top taken out (replaced).
      if (r.removedNodes.length && topGone()) return true;
    }
    if (r.type === 'attributes' && topAncestors.has(t)) return true;
    if (t === document.documentElement || t === document.body) return r.type === 'attributes';
    return inTopOnce(t);
  };
  // Settled: no scroll of a top-moving scroller for 200 ms (or a scrollend), then two frames with the same offsets.
  const settle = () => {
    const o = offsets();
    requestAnimationFrame(() => requestAnimationFrame(() => {
      if (!scrolling) return;
      if (performance.now() - lastScroll < 200 || offsets() !== o) { if (!settleTimer) settleTimer = setTimeout(check, 200); return; }
      scrolling = false;
      send();
    }));
  };
  const check = () => {
    settleTimer = 0;
    const idle = performance.now() - lastScroll;
    if (idle < 200) { settleTimer = setTimeout(check, 200 - idle); return; }
    settle();
  };
  const onScroll = e => {
    if (!relevantScroll(e.target)) return;
    belowTopParents = new WeakMap();
    lastScroll = performance.now();
    if (!scrolling) { scrolling = true; disconnectMO(); send(); }  // moving: reported at once (a capture under way is dropped)
    else if (isAtTop() !== atTop) send();
    if (!atTop) probeSoon();  // what's under the bar, as the page moves under it
    if (!settleTimer) settleTimer = setTimeout(check, 200);
  };
  const start = () => {
    // Hover and focus restyle the top without a mutation or a transition: only for the top's own elements (scrolled,
    // those under the bar: looked at again within 250 ms).
    // Only crossing into, out of or between the top's elements: moving within one restyles nothing new there.
    const pointer = e => {
      if (scrolling || dirtySent || !contributors.length || e.target === e.relatedTarget) return;
      if (topOf(e.target) !== topOf(e.relatedTarget)) dirty();
    };
    const scrollEnded = e => { if (scrolling && relevantScroll(e.target)) settle(); };
    // On the document (captured: also a scrolling body's and inner scrollers' events, which don't reach the window) and
    // on each open shadow root met: inside one, events keep their own targets (a crossing between a web component's
    // children) and its scrollers' events (which don't leave it) are seen.
    const listen = target => {
      for (const type of ['pointerover', 'pointerout', 'focusin', 'focusout']) target.addEventListener(type, pointer, true);
      target.addEventListener('scroll', onScroll, { passive: true, capture: true });
      target.addEventListener('scrollend', scrollEnded, { capture: true });
    };
    let endedProbe = null;
    const checkEnded = t => {
      if (timer || scrolling || dirtySent || document.hidden || !t || t.nodeType !== 1 || !t.isConnected) return;
      if (!endedProbe) {
        const batch = new Set();
        endedProbe = batch;
        requestAnimationFrame(() => setTimeout(() => {
          if (endedProbe !== batch) return;
          endedProbe = null;
          if (timer || scrolling || dirtySent || document.hidden) return;
          for (const el of batch) {
            if (!el.isConnected) continue;
            const r = el.getBoundingClientRect();
            if (r.top < 30 && r.bottom > 0 && r.width > 0) { later(); return; }
            if (el.nodeName === 'IFRAME' && r.top >= 30) {
              const p = el.parentElement;
              if (p && p !== document.body && p !== document.documentElement && p.getBoundingClientRect().top >= 30) {
                belowTopParents.set(p, performance.now());
              }
            }
          }
        }, 0));
      }
      if (endedProbe.size < 16) endedProbe.add(t);
    };
    const ended = e => {
      if (document.hidden) { pendingVisibleSend = true; return; }
      const t = e && e.target;
      if (!t) return;
      if (inTop(t)) dirty();
      else if (topAncestors.has(t) || t === document.documentElement || t === document.body) later();
      else checkEnded(t);
    };
    let quietPauseMs = 200;
    try {
      const options = { subtree: true, childList: true, attributes: true };
      const styleOpts = { subtree: true, characterData: true };
      let observedStyles = new WeakSet();
      const knownStyles = new WeakSet();
      const sheetCounts = new WeakMap();
      let moAttached = false, moResumeTimer = 0, quietBurst = 0, quietBurstAt = 0;
      const observeStyle = s => {
        if (!s) return;
        knownStyles.add(s);
        if (!moAttached || observedStyles.has(s)) return;
        observedStyles.add(s);
        try { mo.observe(s, styleOpts); } catch (e) {}
      };
      const observeRootStyles = root => {
        const sheets = root && root.styleSheets;
        if (!sheets) return;
        const len = sheets.length;
        sheetCounts.set(root, len);
        for (let i = 0; i < len; i++) {
          const owner = sheets[i].ownerNode;
          if (isStyle(owner)) {
            knownStyles.add(owner);
            if (root !== document || !document.head || !document.head.contains(owner)) observeStyle(owner);
            else observedStyles.add(owner);
          }
        }
      };
      const syncSheets = root => {
        const sheets = root && root.styleSheets;
        if (!sheets) return false;
        const len = sheets.length;
        const prev = sheetCounts.get(root);
        let changed = prev !== len;
        sheetCounts.set(root, len);
        for (let i = 0; i < len; i++) {
          const owner = sheets[i].ownerNode;
          if (!isStyle(owner)) continue;
          if (!knownStyles.has(owner)) {
            knownStyles.add(owner);
            changed = true;
          }
          if (moAttached && !observedStyles.has(owner)) {
            if (root !== document || !document.head || !document.head.contains(owner)) observeStyle(owner);
            else observedStyles.add(owner);
          }
        }
        return changed;
      };
      const syncSheetsAll = () => {
        let changed = syncSheets(document);
        for (let i = 0; i < watchedRefs.length; i++) {
          const sr = watchedRefs[i].deref();
          if (sr && sr.host && sr.host.isConnected && syncSheets(sr)) changed = true;
        }
        return changed;
      };
      let slowUnchanged = 0;
      let lastSlowAt = 0;
      const armSlowCheck = delay => {
        if (timer || slowTimer) return;
        const now = performance.now();
        if (lastSlowAt && now - lastSlowAt > 15000) slowUnchanged = 0;
        const backoffDelay = slowUnchanged === 0 ? delay : (slowUnchanged === 1 ? Math.max(delay, 2500) : Math.max(delay, 8000));
        slowTimer = setTimeout(() => {
          slowTimer = 0;
          if (!atTop || scrolling) return;
          if (document.visibilityState === 'visible') {
            lastSlowAt = performance.now();
            const before = last;
            send();
            if (last === before) slowUnchanged = Math.min(2, slowUnchanged + 1);
            else slowUnchanged = 0;
          } else {
            pendingVisibleSend = true;
          }
        }, backoffDelay);
      };
      const mo = new MutationObserver(records => {
        let hasNonProbe = false;
        let sawChildList = false;
        let nestedSheetChanged = false;
        for (let i = 0; i < records.length; i++) {
          const r = records[i];
          if (r.type !== 'childList') {
            hasNonProbe = true;
            continue;
          }
          const added = r.addedNodes, removed = r.removedNodes;
          const aLen = added.length, rLen = removed.length;
          if (!hasNonProbe && ((aLen > 0 && !onlyProbes(added)) || (rLen > 0 && !onlyProbes(removed)))) {
            hasNonProbe = true;
          }
          if (aLen > 0 || rLen > 0) {
            sawChildList = true;
            for (let j = 0; j < aLen; j++) {
              const n = added[j];
              if (n.nodeType === 1 && (isStyle(n) || n.nodeName === 'HEAD')) observeStyle(n);
            }
          }
          if (watchedShadows > 0) {
            const root = r.target && r.target.getRootNode ? r.target.getRootNode() : null;
            if (root && root !== document && syncSheets(root)) nestedSheetChanged = true;
          }
        }
        if (!hasNonProbe) return;
        if (sawChildList && syncSheets(document)) nestedSheetChanged = true;
        if (scrolling) return;
        if (!atTop || last === null) { later(); return; }
        if (dirtySent) return;
        readBatch();
        const relevant = nestedSheetChanged || records.some(relevantMutation);
        readBatch();  // keeps no node the page took out
        if (relevant) {
          quietBurst = 0;
          quietPauseMs = 200;
          slowUnchanged = 0;
          // Up to 3 times between reports, check if root attribute mutations (or non-visual data-*/aria-* metadata
          // attributes on a reusable top ancestor) actually changed what's under the top bar before firing a `dirty()`
          // IPC and holding top sampling.
          const allSafeAttrOnly = !nestedSheetChanged && records.every(r =>
            r.type === 'attributes' && r.attributeName !== 'style' &&
            (r.target === document.documentElement || r.target === document.body ||
             (topAncestors.has(r.target) && /^(?:data-|aria-)/i.test(r.attributeName || ''))));
          if (allSafeAttrOnly && unchangedChecks < 3 && send(undefined, true)) {
            unchangedChecks++;
            return;
          }
          dirty();
          return;
        }
        // Sustained burst of mutations unrelated to the top strip (e.g. heavy SPA / benchmark DOM loops): pause
        // MutationObserver with exponential backoff (200 -> 400 -> 800 -> 1600 ms) so Blink avoids allocating
        // MutationRecords on every microtask, while resume checks guarantee top-bar accuracy once the burst settles.
        const now = performance.now();
        if (now - quietBurstAt > 120) { quietBurst = 0; quietBurstAt = now; }
        quietBurst += records.length >= 8 ? 2 : 1;
        if (quietBurst >= 6) {
          quietBurst = 0;
          pauseMO(quietPauseMs);
          quietPauseMs = Math.min(1600, quietPauseMs * 2);
          return;
        }
        // Fixed-deadline safety net for late fixed/sticky overlays or portals appended near the end of <body>:
        // does not fire speculative `dirty()` IPC and cannot be starved by continuous unrelated DOM churn.
        if (!timer && !slowTimer) {
          for (const r of records) {
            if (r.type !== 'childList') continue;
            for (const n of r.addedNodes) {
              if (n.nodeType === 1 && !isProbe(n)) {
                armSlowCheck(850);
                return;
              }
            }
          }
        }
      });
      disconnectMO = () => {
        if (moResumeTimer) { clearTimeout(moResumeTimer); moResumeTimer = 0; }
        if (!moAttached || (!Ref && watchedShadows > 0)) return;
        mo.disconnect();
        moAttached = false;
        observedStyles = new WeakSet();
      };
      attachMO = () => {
        if (moResumeTimer) { clearTimeout(moResumeTimer); moResumeTimer = 0; }
        if (moAttached || scrolling || dirtySent || document.hidden) return;
        try {
          mo.observe(document.documentElement, options);
          moAttached = true;
          if (document.head) observeStyle(document.head);
          observeRootStyles(document);
          for (let i = watchedRefs.length - 1; i >= 0; i--) {
            const sr = watchedRefs[i].deref();
            if (!sr) {
              watchedRefs.splice(i, 1);
              continue;
            }
            if (!sr.host || !sr.host.isConnected) continue;
            try {
              mo.observe(sr, options);
              observeRootStyles(sr);
            } catch (e) {}
          }
          if (Ref) watchedShadows = watchedRefs.length;
        } catch (e) {
          moAttached = false;
        }
      };
      pauseMO = ms => {
        if (!Ref && watchedShadows > 0) return;
        disconnectMO();
        moResumeTimer = setTimeout(() => {
          moResumeTimer = 0;
          if (scrolling || dirtySent || document.hidden) return;
          const changed = syncSheetsAll() || theme() !== lastTheme;
          if (changed) {
            slowUnchanged = 0;
            dirty();
          } else if (!timer && !slowTimer) {
            armSlowCheck(450);
          }
          attachMO();
        }, ms);
      };
      // Sites also switch themes through custom attributes, e.g. data-theme / data-color-mode.
      // Scope characterData observation to <head> and <style> elements rather than the whole <body> subtree so text
      // updates inside web apps do not activate Blink's CharacterDataMutationScope across the page.
      attachMO();
      watch = sr => {
        if (watched.has(sr)) return;
        watched.add(sr);
        if (Ref) watchedRefs.push(new Ref(sr));
        watchedShadows++;
        try {
          if (moAttached) {
            mo.observe(sr, options);
            observeRootStyles(sr);
          } else {
            sheetCounts.set(sr, sr.styleSheets ? sr.styleSheets.length : 0);
          }
        } catch (e) {}
        sr.addEventListener('transitionend', ended, true);
        sr.addEventListener('animationend', ended, true);
        listen(sr);
      };
    } catch (e) {}
    // When invoked from kMainFrameBootstrap's post-DCL first-paint task (`immediate`), run the initial measurement
    // directly here (no second rAF delay); on the fallback path, wait for first paint before flushing layout.
    // Skip initial/event-driven layout reads on hidden background tabs — `visibilitychange` flushes immediately on show.
    if (document.hidden) {
      pendingVisibleSend = true;
    } else if (immediate) {
      if (document.readyState === 'complete') {
        revalidate();
        reportTwice();
      } else {
        send();
      }
    } else {
      let ran = false;
      const firstSend = () => { if (!ran) { ran = true; if (document.hidden) { pendingVisibleSend = true; return; } send(); } };
      requestAnimationFrame(() => setTimeout(firstSend, 0));
      setTimeout(firstSend, 50);
    }
    matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
      if (document.hidden) { pendingVisibleSend = true; return; }
      dirty();
    });
    document.addEventListener('load', e => {
      if (document.hidden) { pendingVisibleSend = true; return; }
      const t = e && e.target;
      if (!t || t.nodeType !== 1) return;
      const tag = t.nodeName;
      if (tag === 'LINK' || tag === 'STYLE') { later(); return; }
      if (document.readyState !== 'complete') return;
      if (tag === 'IMG') { later(); return; }
      if (tag === 'IFRAME') {
        if (topAncestors.has(t) || inTop(t)) later();
        else {
          const p = t.parentElement;
          const cachedAt = p ? belowTopParents.get(p) : undefined;
          const pos = t.style ? t.style.position : '';
          const skip = cachedAt !== undefined && (performance.now() - cachedAt) < 1500 &&
            pos !== 'fixed' && pos !== 'sticky';
          if (!skip) checkEnded(t);
        }
      }
    }, true);
    document.addEventListener('transitionend', ended, true);
    document.addEventListener('animationend', ended, true);
    listen(document);
    // Back / forward from the back-forward cache shows this page again without a load: report it afresh, and again a
    // moment later (`reportTwice`).
    window.addEventListener('pageshow', e => {
      if (!e.persisted) return;
      if (document.hidden) { pendingVisibleSend = true; pendingForcedSend = true; return; }
      reportTwice();
    });
    window.addEventListener('resize', () => {
      belowTopParents = new WeakMap();
      if (document.hidden) { pendingVisibleSend = true; return; }
      revalidate();
      later();
    });
    document.addEventListener('visibilitychange', () => {
      if (document.hidden) {
        disconnectMO();
        endedProbe = null;
        if (timer) { clearTimeout(timer); timer = 0; pendingVisibleSend = true; }
        if (slowTimer) { clearTimeout(slowTimer); slowTimer = 0; pendingVisibleSend = true; }
        parsed.clear(); shades.clear(); staleSince.clear();
        ctx = null; pixel = null;
        return;
      }
      quietPauseMs = 200;
      if (pendingForcedSend) {
        if (!scrolling) {
          pendingForcedSend = false;
          pendingVisibleSend = false;
          revalidate();
          reportTwice();
        }
      } else if (pendingVisibleSend || dirtySent) {
        if (!scrolling) {
          pendingVisibleSend = false;
          send();
        }
      } else {
        attachMO();
        if (atTop && !scrolling) later();
      }
    });
  };
  // A full report now and another ~300 ms later, changed or not: one that reached the engine ahead of the load start it
  // belongs with (which clears the document it takes reports from) is followed by one that lands after it.
  const reportTwice = () => {
    if (document.hidden) { pendingVisibleSend = true; pendingForcedSend = true; return; }
    last = null;
    send();
    setTimeout(() => {
      if (document.hidden) { pendingVisibleSend = true; pendingForcedSend = true; return; }
      last = null;
      send();
    }, 300);
  };
  const onWindowLoad = () => setTimeout(() => {
    if (document.hidden) { pendingVisibleSend = true; pendingForcedSend = true; return; }
    revalidate();
    reportTwice();
  }, 0);
  if (immediate) {
    start();
    if (document.readyState !== 'complete') {
      // Defer past the synchronous `load` event so revalidate()/send() hit-tests and layout reads never extend loadEventEnd.
      window.addEventListener('load', onWindowLoad, { once: true });
    }
  } else {
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true });
    else start();
    // Defer past the synchronous `load` event so revalidate()/send() hit-tests and layout reads never extend loadEventEnd.
    window.addEventListener('load', onWindowLoad, { once: true });
  }
}))JS";

// Hosted extension action popup: the popup lives in its own (hidden) Chrome window, so "current window" would
// resolve to the popup itself. Resolve currentWindow / lastFocusedWindow queries to the Dew tab the popup
// was opened for (Chrome returns undefined from tabs.getCurrent() in real popups).
const char kPopupShim[] = R"JS((function (T) {
  // Hosted extension popups are not attached to a tab: "current window" would be the popup's own window. The engine
  // makes the target tab's window Chrome's last-focused normal window right before opening the popup, so the target is
  // resolved once, eagerly, through the real APIs (real Chrome tab/window ids).
  // Extension bindings (chrome.tabs) are installed after CEF's OnContextCreated: retry on the next tasks, which
  // still run before the popup's own scripts (they are loaded from the extension package).
  let tries = 0;
  const install = () => {
  if (typeof chrome === 'undefined' || !chrome.tabs) { if (++tries < 200) setTimeout(install, 0); return; }
  if (chrome.tabs.__dewShim) return;
  const tabs = chrome.tabs, wins = chrome.windows;
  const query = tabs.query.bind(tabs);
  // A private page lives in an off-the-record profile of its own: Chrome's tabs / windows APIs only show extensions
  // their profile's primary incognito profile, so the page isn't among the tabs the popup can see. Stand in for it
  // (URL, title, incognito) instead of resolving to another window's tab; APIs that need the real tab (sendMessage,
  // scripting) can't reach it.
  const P = T && T.privatePage ? T.privatePage : null;
  const NONE = typeof tabs.TAB_ID_NONE === 'number' ? tabs.TAB_ID_NONE : -1;
  const NOWIN = wins && typeof wins.WINDOW_ID_NONE === 'number' ? wins.WINDOW_ID_NONE : -1;
  const privateTab = () => ({ id: NONE, index: 0, windowId: NOWIN, openerTabId: undefined, highlighted: true, active: true,
    selected: true, pinned: false, audible: false, discarded: false, autoDiscardable: true, frozen: false, groupId: -1,
    mutedInfo: { muted: false }, incognito: true, url: P.url, pendingUrl: undefined, title: P.title, status: 'complete',
    width: innerWidth, height: innerHeight, lastAccessed: Date.now() });
  const privateWindow = o => Object.assign({ id: NOWIN, focused: true, incognito: true, alwaysOnTop: false, type: 'normal',
    state: 'normal' }, o && o.populate ? { tabs: [privateTab()] } : {});
  const getLastFocused = wins && wins.getLastFocused ? wins.getLastFocused.bind(wins) : null;
  const getWin = wins && wins.get ? wins.get.bind(wins) : null;
  // CEF's toolbar-less Chrome-style windows are Chrome "popup" windows, so both types count; never the popup's own.
  const getCurrent = wins && wins.getCurrent ? wins.getCurrent.bind(wins) : null;
  const own = getCurrent && !P ? getCurrent().then(w => w.id, () => null) : Promise.resolve(null);
  const resolve = async () => {
    if (!getLastFocused || P) return null;
    try {
      const w = await getLastFocused({ windowTypes: ['normal', 'popup'] });
      return w && w.id !== await own ? w.id : null;
    } catch (e) { return null; }
  };
  // A side panel stays while the page in front changes (Chrome's own is in the window, whose active tab changes): its
  // "current window" is the page Chrome takes as last focused at each call, which the engine keeps the Dew page in front.
  const pinned = resolve();
  const target = () => (T && T.follows ? resolve() : pinned);
  const wrap = fn => function (...args) {
    const cb = typeof args[args.length - 1] === 'function' ? args.pop() : null;
    const p = fn.apply(this, args);
    if (cb) { p.then(r => cb(r), () => cb(undefined)); return undefined; }
    return p;
  };
  const define = (obj, name, value) => {
    try { Object.defineProperty(obj, name, { value, configurable: true, writable: true }); }
    catch (e) { try { obj[name] = value; } catch (e2) {} }
  };
  define(tabs, 'query', wrap(async function (q) {
    q = Object.assign({}, q || {});
    if (P && (q.currentWindow === true || q.lastFocusedWindow === true || q.windowId === NOWIN)) {
      return q.active === false || q.incognito === false ? [] : [privateTab()];
    }
    if (q.currentWindow === true || q.lastFocusedWindow === true) {
      const w = await target();
      if (w !== null) { delete q.currentWindow; delete q.lastFocusedWindow; q.windowId = w; }
    }
    return query(q);
  }));
  define(tabs, 'getCurrent', wrap(async function () { return undefined; }));
  // A tab the popup opens without a window goes to the page's window, as from Chrome's toolbar popup. Without it Chrome
  // takes the popup's own window: an `openerTabId` (the page, from the query above) is then in another window and Chrome
  // refuses the tab ("Tab opener must be in the same window"). A private page the extension sees (patch 0052): so
  // Chrome makes it in the page's off-the-record profile, as from a popup in an Incognito window (without it, the
  // shared profile). An extension page still opens in a normal window (Chrome's spanning rule). The page's window gone
  // meanwhile: as the extension asked, unless the page is private (never in the shared profile). Chrome's own create
  // runs with the caller's callback, so a refused tab still sets chrome.runtime.lastError for it; a window the
  // extension names goes to Chrome as it is.
  if (!P && tabs.create) {
    const create = tabs.create.bind(tabs);
    const gone = message => !(T && T.incognito) && /No window with id/.test(String(message));
    define(tabs, 'create', function (props, cb) {
      if (props && props.windowId !== undefined) return create(...arguments);
      const asked = Object.assign({}, props || {});
      const routed = target();
      if (typeof cb === 'function') {
        routed.then(w => {
          if (w === null) return create(asked, cb);
          create(Object.assign({}, asked, { windowId: w }), function (...result) {
            const error = chrome.runtime.lastError;
            if (error && gone(error.message)) return create(asked, cb);
            cb.apply(this, result);
          });
        });
        return undefined;
      }
      return routed.then(async w => {
        if (w !== null) {
          try { return await create(Object.assign({}, asked, { windowId: w })); }
          catch (e) { if (!gone(e && e.message)) throw e; }
        }
        return create(asked);
      });
    });
  }
  if (P && tabs.get) {
    const get = tabs.get.bind(tabs);
    define(tabs, 'get', wrap(async function (id) { return id === NONE ? privateTab() : get(id); }));
  }
  // The page's window is the person's browser window, as Chrome's toolbar popup sees its own: a normal one, for any
  // `windowTypes` that allows one. Chrome calls Dew's toolbar-less windows "popup", so passing `windowTypes: ['normal']` on
  // (Checker Plus for Gmail asks so when the current window looks like a popup) refused the page's window ("No window
  // with id"), and the extension opened nothing. A filter of other types only gets what it got before: the page's
  // window as Chrome has it (every Dew page is a Chrome "popup" window, so the shim can't tell one from an extension's).
  // Chromium patch 0064 has Chrome itself call Dew's pages normal windows. Once it is in the release engine (and no
  // older engine is supported), the `windowTypes` handling and the 'popup' → 'normal' rewrite here can go: `current`
  // is then getWin(target()) with the caller's options. Until then a popup whose target is a
  // site's pop-up window gets 'normal' here where Chrome, with 0064, says 'popup'.
  if (getWin) {
    const current = wrap(async function (o) {
      if (P) return privateWindow(o);
      const w = await target();
      if (w === null) return getLastFocused(o || {});
      const types = o && Array.isArray(o.windowTypes) && o.windowTypes.length ? o.windowTypes : null;
      if (types && !types.includes('normal')) return getWin(w, o);
      const options = Object.assign({}, o || {});
      delete options.windowTypes;
      try {
        const win = await getWin(w, options);
        return win && win.type === 'popup' ? Object.assign(win, { type: 'normal' }) : win;
      } catch (e) {}
      return getLastFocused(o || {});
    });
    define(wins, 'getCurrent', current);
    define(wins, 'getLastFocused', current);
  }
  define(tabs, '__dewShim', true);
  };
  install();
}))JS";

class HelperApp;
HelperApp* g_helper_app = nullptr;

class HelperApp : public CefApp, public CefRenderProcessHandler, public CefLoadHandler {
 public:
  HelperApp() { g_helper_app = this; }
  ~HelperApp() override {
    if (g_helper_app == this) {
      g_helper_app = nullptr;
    }
  }

  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  static void OnNativeFormWakeTrampoline(uint64_t hi, uint64_t lo) {
    if (g_helper_app) {
      g_helper_app->OnNativeFormWake(hi, lo);
    }
  }

  static void OnNativeFormResetTrampoline(uint64_t hi, uint64_t lo) {
    if (g_helper_app) {
      g_helper_app->OnNativeFormReset(hi, lo);
    }
  }

  static void OnNativeTrustedInputTrampoline(uint64_t hi, uint64_t lo) {
    if (g_helper_app) {
      g_helper_app->OnNativeTrustedInput(hi, lo);
    }
  }

  static void OnNativeFormSubmitTrampoline(uint64_t hi, uint64_t lo, int kind) {
    if (g_helper_app) {
      g_helper_app->OnNativeFormSubmit(hi, lo, kind);
    }
  }

  static void OnNativeMediaWakeTrampoline(uint64_t hi, uint64_t lo, int kind) {
    if (g_helper_app) {
      g_helper_app->OnNativeMediaWake(hi, lo, kind);
    }
  }

  // A main frame committed a document in this renderer (before the engine hears of the commit and asks about it,
  // DEW_MSG_CONTENT): the document of the moment, not loaded yet. One per page: its earlier main frame here is
  // forgotten (a document that replaced another in a new frame, one left in the back-forward cache: the engine takes the
  // load end of a page that comes back from it, whose DOMContentLoaded doesn't come again).
  void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType transition_type) override {
    // Every frame's new document, before its parser runs a page script: the passkey stand-ins. Blink tells CEF of
    // a new main world (OnContextCreated) before it installs the secure-context interfaces (PublicKeyCredential,
    // navigator.credentials: LocalWindowProxy::Initialize, DidCreateScriptContext then InstallConditionalFeatures),
    // so they're added here, at commit, where the document's context is whole (made now if it wasn't yet).
    // Arm the passkey gate at commit (after Blink installs secure-context interfaces) for all secure frames so
    // synchronous scripts cannot bypass the gate, while skipping empty/about:/data:/non-loopback-http subframes so
    // blank and insecure iframes never force V8 context creation.
    if (frame) {
      const std::string fkey = frame->GetIdentifier().ToString();
      context_created_.erase(fkey);
      EraseNoFieldScripts(fkey);
      if (!frame->IsMain()) {
        if (loading_subframes_.size() > subframe_cache_prune_at_ ||
            no_field_scripts_.size() > subframe_cache_prune_at_) {
          PruneDeadSubframeCaches();
        }
        loading_subframes_.insert(fkey);
        EraseDeferredSubframeWake(fkey);
      }
      if (browser) {
        RegisterFrameToken(browser->GetIdentifier(), fkey);
        if (NativePrintHoldActive()) {
          auto bit = browsers_.find(browser->GetIdentifier());
          if (bit != browsers_.end() && bit->second.shown >= 0) {
            PushFrameShown(fkey, bit->second.shown);
          }
        }
      }
    }
    // Developer mode's "Run this page without Dew": no passkey stand-ins, no native broken-link/print-hold hooks, and
    // no spare's notification mute here either (OnContextCreated and SetUpDocument skip the rest).
    const bool without_dew = frame && browser && RunsWithoutDewAtLoadStart(browser, frame);
    if (frame) {
      if (without_dew) {
        const std::string fkey = frame->GetIdentifier().ToString();
        EraseFieldsHooks(fkey);
        ErasePendingFields(fkey);
      }
      PushFrameNativeHooks(browser, frame, without_dew);
    }
    if (without_dew) {
      // nothing of Dew's in this document
    } else if (frame && NativePasskeyGateActive()) {
      // With patch 0049 enforcing the passkey gate natively inside Blink, skip creating eager V8 contexts for
      // script-free subframes (e.g. ads/trackers/blank iframes). Still realize the main-world context for main frames
      // (1 per tab, for color/media/edit/content observers and Tweaks) and for subframes matched by a non-deferred user
      // script; script-free form subframes (e.g. card-frame.html) wake lazily in OnFocusedNodeChanged on first focus.
      const std::string url = frame->GetURL().ToString();
      const bool skip_empty_or_data = url.empty() || (url.size() >= 5 && strncasecmp(url.c_str(), "data:", 5) == 0);
      if (!skip_empty_or_data) {
        if (frame->IsMain()) {
          (void)frame->GetV8Context();
        } else if (browser) {
          auto it = browsers_.find(browser->GetIdentifier());
          if (it != browsers_.end()) {
            const bool late_fields = !kFieldsInjectStart && NativeFormSignalActive(it->second);
            const ParsedURLParts parsed_url = ParseURLView(url);
            const bool is_http_or_https = parsed_url.valid && (parsed_url.scheme == "http" || parsed_url.scheme == "https");
            std::string srcdoc_url;
            ParsedURLParts srcdoc_parsed;
            bool srcdoc_http = false;
            if (!late_fields && IsAboutSrcdocURL(url)) {
              for (CefRefPtr<CefFrame> anc = frame->GetParent(); anc && anc->IsValid(); anc = anc->GetParent()) {
                const std::string aurl = anc->GetURL().ToString();
                if (IsAboutBlankOrSrcdocURL(aurl)) {
                  if (anc->IsMain()) {
                    break;
                  }
                  continue;
                }
                srcdoc_url = aurl;
                break;
              }
              if (!srcdoc_url.empty()) {
                srcdoc_parsed = ParseURLView(srcdoc_url);
                srcdoc_http = srcdoc_parsed.valid && (srcdoc_parsed.scheme == "http" || srcdoc_parsed.scheme == "https");
              }
            }
            bool needs_context = false;
            for (const auto& s : BuiltInWebStoreScripts()) {
              if (!SkipScript(s.name) && ScriptApplies(s, parsed_url, is_http_or_https, /*is_main=*/false)) {
                needs_context = true;
                break;
              }
            }
            if (!needs_context && it->second.scripts) {
              for (const auto& s : *it->second.scripts) {
                if (SkipScript(s.name)) {
                  continue;
                }
                const bool applies =
                    (s.prelude == kFieldsPrelude && IsAboutSrcdocURL(url) && !late_fields)
                        ? (srcdoc_http && ScriptApplies(s, srcdoc_parsed, srcdoc_http, /*is_main=*/false))
                        : ScriptApplies(s, parsed_url, is_http_or_https, /*is_main=*/false);
                if (!applies) {
                  continue;
                }
                if (NativeBrokenLinkRepairActive() && s.name == "dew-broken-link-repair") {
                  continue;
                }
                if (late_fields && s.start && s.prelude == kFieldsPrelude && s.prelude_source) {
                  continue;
                }
                needs_context = true;
                break;
              }
            }
            if (needs_context) {
              (void)frame->GetV8Context();
            }
          }
        }
      }
    } else if (frame && !kChromiumPasskeyFlows.all()) {
      const std::string url = frame->GetURL().ToString();
      // Plain remote http:// origins, data: URLs, and uncommitted/blank subframes without secure context do not need
      // eager V8 context creation here (about: subframes still get lazy OnContextCreated trapping if scripted).
      CefRefPtr<CefCommandLine> cmd = CefCommandLine::GetGlobalCommandLine();
      const bool has_unsafely_secure = cmd && cmd->HasSwitch("unsafely-treat-insecure-origin-as-secure");
      bool skip_insecure_http =
          url.empty() ||
          (url.size() >= 5 && strncasecmp(url.c_str(), "data:", 5) == 0) ||
          (!frame->IsMain() && url.size() >= 11 && strncasecmp(url.c_str(), "about:blank", 11) == 0);
      if (!skip_insecure_http && !has_unsafely_secure && url.size() > 7 && strncasecmp(url.c_str(), "http://", 7) == 0) {
        CefURLParts parts;
        if (CefParseURL(url, parts)) {
          std::string host = CefString(&parts.host).ToString();
          for (char& ch : host) {
            ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
          }
          while (!host.empty() && host.back() == '.') {
            host.pop_back();
          }
          const bool is_loopback =
              host == "localhost" ||
              (host.size() > 10 && host.compare(host.size() - 10, 10, ".localhost") == 0) ||
              host.rfind("127.", 0) == 0 ||
              host == "[::1]" ||
              host == "::1";
          skip_insecure_http = !host.empty() && !is_loopback;
        }
      }
      if (!skip_insecure_http) {
        CefRefPtr<CefV8Context> context = frame->GetV8Context();
        if (context && context->IsValid() && context->Enter()) {
          InstallPasskeyGate(frame, context, /*allow_deferred=*/false);
          context->Exit();
        }
      }
    }
    if (browser && frame && !without_dew) {
      auto bit = browsers_.find(browser->GetIdentifier());
      if (bit != browsers_.end() && bit->second.speculative_preload == 1) {
        const std::string url = frame->GetURL().ToString();
        if (IsWeb(url) || IsBlankFrameOfWebPage(frame)) {
          CefRefPtr<CefV8Context> context = frame->GetV8Context();
          if (context && context->IsValid() && context->Enter()) {
            InstallSpareNotificationMute(browser, frame, context);
            context->Exit();
          }
        }
      }
      SetUpKeptWindowDocument(browser, frame);
    }
    if (!browser || !frame || !frame->IsMain()) {
      return;
    }
    std::string& current = main_frames_[browser->GetIdentifier()];
    content_.erase(current);
    current = frame->GetIdentifier().ToString();
    content_[current] = MainContent();
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int /*httpStatusCode*/) override {
    if (!frame || frame->IsMain()) {
      return;
    }
    const std::string fkey = frame->GetIdentifier().ToString();
    loading_subframes_.erase(fkey);
    auto wit = deferred_subframe_wakes_.find(fkey);
    if (wit == deferred_subframe_wakes_.end()) {
      return;
    }
    const int browser_id = browser ? browser->GetIdentifier() : wit->second.browser_id;
    auto bit = browsers_.find(browser_id);
    if (bit != browsers_.end() && bit->second.shown == 0) {
      return;
    }
    EraseDeferredSubframeWake(fkey);
    if (browser && !RunsWithoutDewAtLoadStart(browser, frame)) {
      ArmSubframeFields(browser_id, frame, "engine", /*replay_focusin=*/false);
    }
  }

  void OnLoadError(CefRefPtr<CefBrowser> /*browser*/,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode /*errorCode*/,
                   const CefString& /*errorText*/,
                   const CefString& /*failedUrl*/) override {
    if (!frame || frame->IsMain()) {
      return;
    }
    const std::string fkey = frame->GetIdentifier().ToString();
    loading_subframes_.erase(fkey);
    EraseDeferredSubframeWake(fkey);
  }

  // The renderer's High refresh rate at its start (patch 0027), before any page: only when the browser process says
  // the switch is live (an engine without the patch never has the switch). Also activate patch 0051/0056 native Blink
  // hooks once per renderer so subframes run with zero JS bootstrap overhead.
  void OnWebKitInitialized() override {
    CefRefPtr<CefCommandLine> command_line = CefCommandLine::GetGlobalCommandLine();
    const bool has_rate = command_line && command_line->HasSwitch(kMainFrameFullRateSwitch);
    const int rate = dew::RendererLaunchMainFrameRate(
        has_rate, has_rate && command_line->GetSwitchValue(kMainFrameFullRateSwitch).ToString() == "1",
        IsPdfRenderer());
    if (rate >= 0) {
      SetMainFrameFullRate(rate == 1);
    }
    // Developer mode's pages without Dew when this renderer started ("<id>:<site>;…").
    if (command_line && command_line->HasSwitch("dew-no-dew-sites")) {
      const std::string list = command_line->GetSwitchValue("dew-no-dew-sites").ToString();
      size_t start = 0;
      while (start < list.size()) {
        size_t end = list.find(';', start);
        const std::string item = list.substr(start, end == std::string::npos ? std::string::npos : end - start);
        const size_t colon = item.find(':');
        if (colon != std::string::npos && colon > 0) {
          no_dew_sites_[atoi(item.substr(0, colon).c_str())] = item.substr(colon + 1);
        }
        if (end == std::string::npos) {
          break;
        }
        start = end + 1;
      }
    }
    auto& nb = NativeBootstrap();
    if (nb.broken_link && nb.set_frame_native_hooks && nb.broken_link(1) == 1) {
      nb.broken_link_active = true;
    }
    if (!kNoEditObserver && nb.trusted_input && nb.trusted_input(&OnNativeTrustedInputTrampoline) == 1) {
      nb.edit_active = true;
    }
    if (!kNoNativeBootstrap && nb.form_submit && nb.form_submit(&OnNativeFormSubmitTrampoline) == 1) {
      nb.form_submit_active = true;
    }
    if (nb.print_hold && nb.set_frame_shown && nb.set_frame_native_hooks && nb.print_hold(1) == 1) {
      nb.print_hold_active = true;
    }
    if (!kNoMediaObserver && nb.media_wake && nb.capture_media_v2 && nb.media_wake(&OnNativeMediaWakeTrampoline) == 1) {
      nb.media_wake_active = true;
    }
    // Probe form-signal exports so SetFormWakeCallbackExport() and FocusedControlIsCandidateExport() are populated
    // before pages commit.
    (void)NativeFormSignalExport();
    if (!kNoNativeBootstrap && SetFormWakeCallbackExport() &&
        SetFormWakeCallbackExport()(&OnNativeFormWakeTrampoline) == 1) {
      nb.form_wake_active = true;
    }
    if (SetFormWakeCallbackFn set_reset = ResolveFormResetCallbackExport()) {
      set_reset(&OnNativeFormResetTrampoline);
    }
  }

  // CEF makes a browser object here per page view, so a page can have two for a moment (a navigation's new view, with
  // the same browser id): its data is the page's, kept until the last of them goes.
  void OnBrowserCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDictionaryValue> extra_info) override {
    const int id = browser->GetIdentifier();
    ++browser_objects_[id];
    live_browsers_[id].push_back(browser);
    BrowserData& d = browsers_[id];
    if (extra_info) {
      // The scripts the browser was created with: never older ones over those an update ("dew.scripts") brought.
      const int version = extra_info->HasKey("scriptsVersion") ? extra_info->GetInt("scriptsVersion") : -1;
      if (version >= d.version) {
        d.version = version;
        d.scripts = SharedScripts(version, extra_info->GetList("scripts"));
      }
      if (extra_info->HasKey("popupTargetTab")) {
        d.popup_target_tab = extra_info->GetInt("popupTargetTab");
        d.popup_target_window = extra_info->GetInt("popupTargetWindow");
        d.popup_target_follows = extra_info->HasKey("popupTargetFollows") && extra_info->GetBool("popupTargetFollows");
      }
      if (d.drm_watch < 0) {
        d.drm_watch = extra_info->HasKey("drmWatch") && extra_info->GetBool("drmWatch") ? 1 : 0;  // a later "dew.drmwatch" is newer
      }
      if (extra_info->HasKey("shown") && d.shown < 0) {
        d.shown = extra_info->GetBool("shown") ? 1 : 0;  // a later "dew.shown" here is newer
      }
      if (extra_info->HasKey("speculativePreload") && d.speculative_preload < 0) {
        d.speculative_preload = extra_info->GetBool("speculativePreload") ? 1 : 0;  // a later "dew.speculative" wins
      }
      if (extra_info->HasKey("popupTargetIncognito")) {
        d.popup_target_incognito = extra_info->GetBool("popupTargetIncognito");
      }
      if (extra_info->HasKey("popupTargetPrivate")) {
        d.popup_target_private = extra_info->GetBool("popupTargetPrivate");
        d.popup_target_url = extra_info->GetString("popupTargetURL").ToString();
        d.popup_target_title = extra_info->GetString("popupTargetTitle").ToString();
      }
    }
    UpdateNativeFormSignal();
  }

  void OnContextReleased(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) override {
    // A print held in that document goes with it (kPrintHold).
    auto it = frame ? print_holds_.find(frame->GetIdentifier().ToString()) : print_holds_.end();
    if (it != print_holds_.end() && it->second.context->IsSame(context)) {
      print_holds_.erase(it);
    }
    auto width_fit = frame ? width_fits_.find(frame->GetIdentifier().ToString()) : width_fits_.end();
    if (width_fit != width_fits_.end() && width_fit->second.context->IsSame(context)) {
      width_fits_.erase(width_fit);
    }
    auto gate = frame ? passkey_gates_.find(frame->GetIdentifier().ToString()) : passkey_gates_.end();
    if (gate != passkey_gates_.end() && gate->second->IsSame(context)) {
      passkey_gates_.erase(gate);
    }
    auto keeper = frame ? passkey_keepers_.find(frame->GetIdentifier().ToString()) : passkey_keepers_.end();
    if (keeper != passkey_keepers_.end() && keeper->second->IsSame(context)) {
      passkey_keepers_.erase(keeper);
    }
    auto spare_notif = frame ? spare_notif_mutes_.find(frame->GetIdentifier().ToString()) : spare_notif_mutes_.end();
    if (spare_notif != spare_notif_mutes_.end() && spare_notif->second.context->IsSame(context)) {
      spare_notif_mutes_.erase(spare_notif);
    }
    // The document's media control goes with it too: a button pressed for a page that just left does nothing.
    auto control = frame ? media_controls_.find(frame->GetIdentifier().ToString()) : media_controls_.end();
    if (control != media_controls_.end() && control->second.context->IsSame(context)) {
      media_controls_.erase(control);
    }
    auto pending = frame ? pending_fields_.find(frame->GetIdentifier().ToString()) : pending_fields_.end();
    if (pending != pending_fields_.end() && pending->second.context->IsSame(context)) {
      ErasePendingFields(pending->first);
    }
    auto pending_media = frame ? pending_media_.find(frame->GetIdentifier().ToString()) : pending_media_.end();
    if (pending_media != pending_media_.end() && pending_media->second->IsSame(context)) {
      pending_media_.erase(pending_media);
    }
    auto keeper_arm = frame ? keeper_arms_.find(frame->GetIdentifier().ToString()) : keeper_arms_.end();
    if (keeper_arm != keeper_arms_.end() && keeper_arm->second.context->IsSame(context)) {
      keeper_arms_.erase(keeper_arm);
    }
    auto pending_color = frame ? pending_colors_.find(frame->GetIdentifier().ToString()) : pending_colors_.end();
    if (pending_color != pending_colors_.end() && pending_color->second->IsSame(context)) {
      pending_colors_.erase(pending_color);
    }
    auto created = frame ? context_created_.find(frame->GetIdentifier().ToString()) : context_created_.end();
    if (created != context_created_.end() && created->second->IsSame(context)) {
      context_created_.erase(created);
    }
    auto sec_orig = frame ? context_security_origins_.find(frame->GetIdentifier().ToString()) : context_security_origins_.end();
    if (sec_orig != context_security_origins_.end() && sec_orig->second.context &&
        sec_orig->second.context->IsSame(context)) {
      context_security_origins_.erase(sec_orig);
    }
    auto blank = frame ? initial_empty_.find(frame->GetIdentifier().ToString()) : initial_empty_.end();
    if (blank != initial_empty_.end() && blank->second.context->IsSame(context)) {
      initial_empty_.erase(blank);
    }
    auto armed_sf = frame ? armed_subframe_fields_.find(frame->GetIdentifier().ToString()) : armed_subframe_fields_.end();
    if (armed_sf != armed_subframe_fields_.end() && armed_sf->second->IsSame(context)) {
      armed_subframe_fields_.erase(armed_sf);
    }
    if (frame) {
      const std::string fkey = frame->GetIdentifier().ToString();
      FlushPendingSubmitReplies(fkey, context);
      auto hooks = fields_hooks_.find(fkey);
      if (hooks != fields_hooks_.end() && hooks->second.context && hooks->second.context->IsSame(context)) {
        if (!frame->IsMain() && frame->IsValid() &&
            (!hooks->second.doc_stream_nonce.empty() || !hooks->second.retiring_doc_nonce.empty())) {
          CefRefPtr<CefProcessMessage> retire = CefProcessMessage::Create(kMsgFieldRetire);
          CefRefPtr<CefListValue> rargs = retire->GetArgumentList();
          rargs->SetString(0, hooks->second.doc_stream_nonce);
          if (!hooks->second.retiring_doc_nonce.empty()) {
            rargs->SetString(1, hooks->second.retiring_doc_nonce);
          }
          frame->SendProcessMessage(PID_BROWSER, retire);
        }
        EraseFieldsHooks(fkey);
      }
      auto nset = native_field_setters_.find(fkey);
      if (nset != native_field_setters_.end() && nset->second.context && nset->second.context->IsSame(context)) {
        native_field_setters_.erase(nset);
      }
      auto nfs = no_field_scripts_.find(fkey);
      if (nfs != no_field_scripts_.end() && nfs->second.context->IsSame(context)) {
        EraseNoFieldScripts(fkey);
      }
      loading_subframes_.erase(fkey);
      EraseDeferredSubframeWake(fkey);
    }
  }

  void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
    const int id = browser->GetIdentifier();
    auto lit = live_browsers_.find(id);
    if (lit != live_browsers_.end()) {
      auto& vec = lit->second;
      vec.erase(std::remove_if(vec.begin(), vec.end(),
                               [&](const CefRefPtr<CefBrowser>& b) { return !b || b->IsSame(browser); }),
                vec.end());
      if (vec.empty()) {
        live_browsers_.erase(lit);
      }
    }
    auto objects = browser_objects_.find(id);
    if (objects != browser_objects_.end() && --objects->second > 0) {
      return;  // the page's other view still uses them
    }
    browser_objects_.erase(id);
    browsers_.erase(id);
    for (auto it = token_to_frame_.begin(); it != token_to_frame_.end();) {
      if (it->second.browser_id == id) {
        loading_subframes_.erase(it->second.frame_id);
        EraseDeferredSubframeWake(it->second.frame_id);
        EraseFieldsHooks(it->second.frame_id);
        ErasePendingFields(it->second.frame_id);
        EraseNoFieldScripts(it->second.frame_id);
        context_security_origins_.erase(it->second.frame_id);
        it = token_to_frame_.erase(it);
      } else {
        ++it;
      }
    }
    for (auto it = deferred_subframe_wakes_.begin(); it != deferred_subframe_wakes_.end();) {
      if (it->second.browser_id == id) {
        loading_subframes_.erase(it->first);
        uint64_t hi = 0, lo = 0;
        if (ParseFrameTokenHex(it->first, &hi, &lo)) {
          deferred_wake_tokens_.erase(FrameTokenKey{hi, lo});
        }
        it = deferred_subframe_wakes_.erase(it);
      } else {
        ++it;
      }
    }
    UpdateNativeFormSignal();
    auto frame = main_frames_.find(id);
    if (frame != main_frames_.end()) {
      EraseFieldsHooks(frame->second);
      ErasePendingFields(frame->second);
      EraseNoFieldScripts(frame->second);
      native_field_setters_.erase(frame->second);
      context_security_origins_.erase(frame->second);
      content_.erase(frame->second);
      main_frames_.erase(frame);
    }
  }

  void OnContextCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) override {
    // CEF calls this for every script context of a frame: the page's main world and each isolated world (extension
    // content scripts, DevTools / CDP worlds), which share the DOM but have their own globals. The bridge, observers
    // and Dew user scripts belong to the page's main world only: an isolated-world copy would expose
    // window.dew to extensions and duplicate every script (e.g. two password scripts on one form).
    if (!IsMainWorld(frame, context)) {
      return;
    }
    const std::string frame_key = frame->GetIdentifier().ToString();
    context_created_[frame_key] = context;
    const std::string sec_origin = ReadContextSecurityOrigin(context);
    context_security_origins_[frame_key] = {context, sec_origin};
    // Developer mode's "Run this page without Dew": nothing of Dew's in this document (no window.dew, passkey stand-ins,
    // observers, native broken-link/print-hold hooks, or user scripts), as in a plain Chromium.
    const bool without_dew = RunsWithoutDew(browser, frame, context);
    PushFrameNativeHooks(browser, frame, without_dew);
    if (without_dew) {
      EraseFieldsHooks(frame_key);
      ErasePendingFields(frame_key);
      native_field_setters_.erase(frame_key);
      return;
    }
    if (browser) {
      RegisterFrameToken(browser->GetIdentifier(), frame_key);
      if (NativePrintHoldActive()) {
        auto bit = browsers_.find(browser->GetIdentifier());
        if (bit != browsers_.end() && bit->second.shown >= 0) {
          PushFrameShown(frame_key, bit->second.shown);
        }
      }
    }
    const std::string url = frame->GetURL().ToString();
    // Capture genuine prototype setters only when a field script can run on this frame and no same-process ancestor
    // already holds them (same-process subframes reuse their ancestor's pre-page-JS setters with zero V8 setup).
    const int field_mask = FieldScriptMask(browser, frame, url, sec_origin);
    if (field_mask != 0 && !FindAncestorFieldSetters(frame, field_mask)) {
      CaptureNativeFieldSetters(frame_key, context, field_mask);
    }
    // For http(s):// documents OnLoadStart runs right before page scripts, after Blink installs secure-context
    // interfaces, so avoid compiling kPasskeyGate twice (and queuing retry timers) in OnContextCreated unless the
    // interfaces are already present or the document is an initial uncommitted empty/about: window.
    const bool may_defer_passkey = url.empty() || url.rfind("about:", 0) == 0;
    if (!NativePasskeyGateActive()) {
      InstallPasskeyGate(frame, context, may_defer_passkey);
    }

    // Patch 0056: zero-JS subframe fast-path. When all subframe hooks (passkey gate, broken-link, edit, print hold,
    // media wake, and form wake/submit/focus) are native in Blink and no non-deferred user script matches this
    // subframe, skip window.dew, kFrameBootstrap, Proxies, capture listeners, and JS evaluation completely.
    if (!frame->IsMain() && NativeSubframeBootstrapActive() && browser &&
        IsZeroJSSubframeEligible(browser->GetIdentifier(), frame_key, url, sec_origin)) {
      return;
    }

    CefRefPtr<Bridge> bridge = EnsureDewBridge(browser, frame, context);
    // Made for a main frame's initial empty document (no URL yet, or about:blank): Blink keeps this window, context and
    // all, when the frame's first navigation goes to a page of the same origin (a pop-up `window.open` sends straight to
    // a page of the opener's site), and then makes no new context for that page. Its setup below then waits for its
    // commit (`SetUpKeptWindowDocument`). Main frames only: an iframe's about:blank document was set up as a web page's
    // blank frame (its observers, print hold), which a second setup would add again (an about:srcdoc kept in it).
    if (frame->IsMain() && IsInitialEmptyURL(url)) {
      initial_empty_[frame_key] = {context, bridge};
    } else {
      initial_empty_.erase(frame_key);
    }
    SetUpDocument(browser, frame, context, bridge);
  }

  // A document committed into a window Blink kept from its frame's initial empty document (see OnContextCreated): set up
  // as a new context's would be, right after its commit and before its parser runs a page script (at the commit itself
  // `document` is still the empty one: `kKeptWindowSetUp`). `window.dew` is the window's already. Once: the window's
  // record goes at the commit, and the setup runs at most once.
  void SetUpKeptWindowDocument(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame) {
    auto it = initial_empty_.find(frame->GetIdentifier().ToString());
    if (it == initial_empty_.end() || IsInitialEmptyURL(frame->GetURL().ToString())) {
      return;
    }
    const InitialEmptyWindow kept = it->second;
    initial_empty_.erase(it);
    // The frame's context of now. A new window's context, if any, was made (and set up) for this document already.
    CefRefPtr<CefV8Context> context = frame->GetV8Context();
    if (!context || !context->IsValid() || !context->IsSame(kept.context) || !context->Enter()) {
      return;
    }
    CefRefPtr<Bridge> bridge = kept.bridge;
    auto done = std::make_shared<bool>(false);  // once, whatever calls it
    // `PrintHoldNative`: the helper's handler that runs a function (not only the print hold's).
    CefRefPtr<PrintHoldNative> setUp = new PrintHoldNative([this, browser, bridge, done](const CefV8ValueList&) -> CefRefPtr<CefV8Value> {
      CefRefPtr<CefV8Context> current = CefV8Context::GetCurrentContext();
      CefRefPtr<CefFrame> f = current ? current->GetFrame() : nullptr;
      if (*done || !f) {
        return nullptr;
      }
      *done = true;
      const std::string fk = f->GetIdentifier().ToString();
      context_created_[fk] = current;  // this document's context, as OnContextCreated notes it
      const std::string sec_origin = ReadContextSecurityOrigin(current);
      context_security_origins_[fk] = {current, sec_origin};
      if (bridge) {
        bridge->SetSecurityOrigin(sec_origin);
      }
      const bool without_dew = RunsWithoutDew(browser, f, current);
      PushFrameNativeHooks(browser, f, without_dew);
      if (without_dew) {
        native_field_setters_.erase(fk);
      } else {
        const int field_mask = FieldScriptMask(browser, f, f->GetURL().ToString(), sec_origin);
        if (field_mask != 0) {
          auto nset = native_field_setters_.find(fk);
          if (nset == native_field_setters_.end() || !nset->second.context || !nset->second.context->IsSame(current) ||
              !SettersCoverMask(nset->second, field_mask)) {
            CaptureNativeFieldSetters(fk, current, field_mask);
          }
        }
      }
      SetUpDocument(browser, f, current, bridge);
      return nullptr;
    });
    RunWithFunction(context, kKeptWindowSetUp, CefV8Value::CreateFunction("setUp", setUp));
    context->Exit();
  }

  static bool IsInitialEmptyURL(const std::string& url) { return url.empty() || url == "about:blank"; }

  // Developer mode's "Run this page without Dew" (`kMsgNoDew`): the page's site, "" when it's off. Kept for the
  // process's life, not with the page's objects here: a page whose last frame left this renderer and comes back (its
  // next document's frame) still has it, before any message for that frame could arrive.
  const std::string& NoDewSite(CefRefPtr<CefBrowser> browser) {
    static const std::string kNone;
    auto it = browser ? no_dew_sites_.find(browser->GetIdentifier()) : no_dew_sites_.end();
    return it == no_dew_sites_.end() ? kNone : it->second;
  }
  std::map<int, std::string> no_dew_sites_;

  // This document of the page gets nothing of Dew's: the page runs without Dew and the document's top-level site is the
  // one it holds for. The top level is the main frame's document: this frame's own address for the main frame, else
  // the main frame's when it's in this process, else the top origin Blink gives the frame (`location.ancestorOrigins`,
  // which an out-of-process frame has). So a frame told the site before a navigation to another site left it (a
  // new site's renderer is told at its frame's creation, the navigation's end only later) still sets up that site's
  // documents. A main frame's initial empty document in such a page gets nothing either.
  bool RunsWithoutDew(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) {
    const std::string& site = NoDewSite(browser);
    if (site.empty() || !frame) {
      return false;
    }
    if (frame->IsMain()) {
      const std::string url = frame->GetURL().ToString();
      return IsInitialEmptyURL(url) || HostInSite(HostOfURL(url), site);
    }
    std::string top;
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    if (main && main->IsValid()) {
      top = main->GetURL().ToString();
    }
    if (top.empty() && context && context->IsValid()) {
      CefRefPtr<CefV8Value> ret;
      CefRefPtr<CefV8Exception> exc;
      if (context->Eval("(()=>{try{const a=location.ancestorOrigins;return a&&a.length?a[a.length-1]:''}catch(e){return ''}})()",
                        "", 1, ret, exc) &&
          ret && ret->IsString()) {
        top = ret->GetStringValue().ToString();
      }
    }
    return HostInSite(HostOfURL(top), site);
  }

  // The same at a document's load start, where no context is made for it: the main frame by its address, any other
  // frame of such a page as the main frame's (or as without Dew when that's in another process: its context's setup,
  // made later, decides by its top origin).
  bool RunsWithoutDewAtLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame) {
    const std::string& site = NoDewSite(browser);
    if (site.empty()) {
      return false;
    }
    if (frame->IsMain()) {
      return HostInSite(HostOfURL(frame->GetURL().ToString()), site);
    }
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    const std::string top = main && main->IsValid() ? main->GetURL().ToString() : "";
    return top.empty() || HostInSite(HostOfURL(top), site);
  }

  // A main world's per-document part: observers, print hold, the content-loaded report, the frame's bootstrap and the
  // user scripts, for the frame's document of now.
  void SetUpDocument(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context,
                     CefRefPtr<Bridge> bridge) {
    if (RunsWithoutDew(browser, frame, context)) {
      return;
    }
    const std::string frame_key = frame->GetIdentifier().ToString();
    const std::string url = frame->GetURL().ToString();
    const bool is_main = frame->IsMain();
    const bool is_web = IsWeb(url);
    const bool is_blank_of_web = !is_web && IsBlankFrameOfWebPage(frame);

    auto it = browsers_.find(browser->GetIdentifier());
    const bool late_fields = it != browsers_.end() && !kFieldsInjectStart && NativeFormSignalActive(it->second) &&
                             eager_fields_on_context_created_.find(frame_key) == eager_fields_on_context_created_.end();
    const ParsedURLParts parsed_url = ParseURLView(url);
    const bool is_http_or_https = parsed_url.valid && (parsed_url.scheme == "http" || parsed_url.scheme == "https");
    const std::string sec_origin = LookupContextSecurityOrigin(frame_key, context);
    PendingFields held_fields;
    std::shared_ptr<const std::vector<UserScript>> scripts_ref;
    std::vector<const UserScript*> run_scripts;
    if (it != browsers_.end()) {
      scripts_ref = it->second.scripts;
      const auto& scripts = *scripts_ref;
      const auto& builtin = BuiltInWebStoreScripts();
      run_scripts.reserve(builtin.size() + scripts.size());
      for (const auto& s : builtin) {
        if (!SkipScript(s.name) && ScriptApplies(s, parsed_url, is_http_or_https, is_main)) {
          run_scripts.push_back(&s);
        }
      }
      for (const auto& s : scripts) {
        if (SkipScript(s.name) || !FieldScriptApplies(s, url, parsed_url, is_http_or_https, sec_origin, is_main)) {
          continue;
        }
        if (NativeBrokenLinkRepairActive() && s.name == "dew-broken-link-repair") {
          continue;
        }
        if (late_fields && s.start && s.prelude == kFieldsPrelude && s.prelude_source) {
          if (!held_fields.prelude_source) {
            held_fields.prelude_source = s.prelude_source;
          }
          held_fields.scripts.push_back(s);
        } else {
          run_scripts.push_back(&s);
        }
      }
    }

    static const bool kMediaEager = getenv("DEW_MEDIA_EAGER") != nullptr;
    int boot_flags = 0;
    if (!kNoEditObserver && !NativeEditObserverActive()) {
      if (is_web) {
        boot_flags |= kBootEditNormal;
      } else if (is_blank_of_web) {
        boot_flags |= kBootEditBlank;
      }
    }
    if (is_web || is_blank_of_web) {
      if (!NativePrintHoldActive()) {
        boot_flags |= kBootPrintHold;
      }
      media_controls_.erase(frame_key);
      if (!kNoMediaObserver) {
        const bool drm_watch = it != browsers_.end() && it->second.drm_watch > 0;
        if (kMediaEager || (drm_watch && !NativeMediaWakeActive())) {
          InstallFullMediaObserver(context, frame_key, nullptr, bridge, /*from_keeper=*/false,
                                   /*native_media_hook=*/NativeMediaWakeActive(), drm_watch);
        } else if (!NativeMediaWakeActive()) {
          boot_flags |= kBootMediaKeeper;
        }
      }
      if (is_main && !kNoColorObserver) {
        boot_flags |= kBootColorDefer;
      }
    } else if (is_main && !kNoColorObserver && url.rfind("chrome-extension://", 0) == 0 &&
               !(it != browsers_.end() && it->second.popup_target_tab > 0)) {
      // Full-tab extension pages (password vaults, dashboards) report their canvas color so growing the page shows
      // their own background instead of white. Hosted toolbar popups (`popup_target_tab > 0`) stay out.
      boot_flags |= kBootColorDefer;
    }
    if (is_main) {
      boot_flags |= kBootContentObserver;
    }
    // On subframes with native bootstrap active, fields arm lazily via C++ (0051 wake / focus / submit / ancestor walk)
    // instead of evaluating kBootFieldsKeeper JS.
    const bool native_subframe_fields = !is_main && NativeSubframeBootstrapActive();
    if (!held_fields.scripts.empty() && !native_subframe_fields) {
      held_fields.context = context;
      boot_flags |= kBootFieldsKeeper;
      for (const auto& s : held_fields.scripts) {
        if (s.name == "dew-passwords") {
          boot_flags |= kBootFieldsHasPw;
        } else if (s.name == "dew-autofill") {
          boot_flags |= kBootFieldsHasAf;
        }
      }
    }
    if (boot_flags != 0) {
      InstallFrameBootstrap(browser->GetIdentifier(), frame_key, context, bridge, boot_flags, std::move(held_fields));
    }

    if (it == browsers_.end()) {
      return;
    }
    if (it->second.speculative_preload == 1 && (is_web || is_blank_of_web)) {
      InstallSpareNotificationMute(browser, frame, context);
    }
    if (it->second.popup_target_tab > 0 && url.rfind("chrome-extension://", 0) == 0) {
      CefRefPtr<CefV8Value> target = CefV8Value::CreateObject(nullptr, nullptr);
      target->SetValue("tab", CefV8Value::CreateInt(it->second.popup_target_tab), V8_PROPERTY_ATTRIBUTE_NONE);
      target->SetValue("follows", CefV8Value::CreateBool(it->second.popup_target_follows), V8_PROPERTY_ATTRIBUTE_NONE);
      target->SetValue("incognito", CefV8Value::CreateBool(it->second.popup_target_incognito), V8_PROPERTY_ATTRIBUTE_NONE);
      if (it->second.popup_target_private) {
        CefRefPtr<CefV8Value> page = CefV8Value::CreateObject(nullptr, nullptr);
        page->SetValue("url", CefV8Value::CreateString(it->second.popup_target_url), V8_PROPERTY_ATTRIBUTE_NONE);
        page->SetValue("title", CefV8Value::CreateString(it->second.popup_target_title), V8_PROPERTY_ATTRIBUTE_NONE);
        target->SetValue("privatePage", page, V8_PROPERTY_ATTRIBUTE_NONE);
      }
      RunWithFunction(context, kPopupShim, target);
    }
    // The shared preludes evaluated in this context so far. One is evaluated on its own, right before the first
    // document-start script here that names it (applies to the frame, isn't skipped): parsed once for all of them (the
    // field detector under dew-passwords and dew-autofill, ~60 KB), and a script's own error, a syntax error included,
    // never stops it or the next script. Statements run in the same order as with a copy at the head of each script
    // (the later copies returned at the detector's guard).
    std::vector<std::string> preludes_run;
    const auto prelude_ran = [&preludes_run](const std::string& name) {
      return std::find(preludes_run.begin(), preludes_run.end(), name) != preludes_run.end();
    };
    bool has_eager_fields = false;
    for (const UserScript* sp : run_scripts) {
      if (sp->prelude == kFieldsPrelude) {
        has_eager_fields = true;
        break;
      }
    }
    if (has_eager_fields) {
      BeginFieldsInstall(frame_key, context);
    }
    bool eager_fields_any_installed = false;
    bool eager_fields_all_ok = true;
    for (const UserScript* sp : run_scripts) {
      const UserScript& s = *sp;
      const bool is_fields_script = s.prelude == kFieldsPrelude;
      const bool needs_prelude = s.prelude_source && !prelude_ran(s.prelude);
      std::string code;
      if (s.start) {
        if (needs_prelude) {
          preludes_run.push_back(s.prelude);
          CefRefPtr<CefV8Value> ret;
          CefRefPtr<CefV8Exception> exc;
          const bool ok = context->Eval(*s.prelude_source, "dew-user-script://" + s.prelude, 1, ret, exc) && !exc;
          if (is_fields_script) {
            if (ok) {
              CaptureFieldScriptHooks(frame_key, context, s.prelude, ret);
            }
            if (ok && (!IsKnownFieldScript(s.prelude) || HasFieldScriptHook(frame_key, context, s.prelude))) {
              eager_fields_any_installed = true;
            } else {
              eager_fields_all_ok = false;
            }
          }
        }
        code = s.source;
      } else {
        // A document-end script brings its prelude into its own DOMContentLoaded run, unless one ran here already.
        const std::string body = needs_prelude ? *s.prelude_source + ";\n" + s.source : s.source;
        code = "(function(){const run=function(){\n" + body +
               "\n};if(document.readyState==='loading'){document.addEventListener('DOMContentLoaded',run,{once:true});}else{run();}})();";
      }
      CefRefPtr<CefV8Value> ret;
      CefRefPtr<CefV8Exception> exc;
      const bool ok = (is_fields_script && s.start)
                          ? EvalFieldScript(context, frame_key, s.name, code, ret, exc)
                          : (context->Eval(code, "dew-user-script://" + s.name, 1, ret, exc) && !exc);
      if (is_fields_script) {
        if (ok && s.start) {
          CaptureFieldScriptHooks(frame_key, context, s.name, ret);
        }
        if (ok && (!s.start || !IsKnownFieldScript(s.name) || HasFieldScriptHook(frame_key, context, s.name))) {
          eager_fields_any_installed = true;
        } else {
          eager_fields_all_ok = false;
        }
      }
    }
    if (has_eager_fields) {
      EndFieldsInstall(frame_key, context, eager_fields_any_installed || HasAnyFieldHooks(frame_key, context));
      if (eager_fields_any_installed && eager_fields_all_ok && !is_main) {
        armed_subframe_fields_[frame_key] = context;
      }
    }
  }

  void OnFocusedNodeChanged(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefDOMNode> node) override {
    if (!frame || kNoFocusReports) {
      return;
    }
    bool editable = false;
    if (node && node->IsElement()) {
      if (node->IsEditable()) {
        editable = true;
      } else if (node->IsFormControlElement()) {
        switch (node->GetFormControlElementType()) {
          case DOM_FORM_CONTROL_TYPE_SELECT_ONE:
          case DOM_FORM_CONTROL_TYPE_SELECT_MULTIPLE:
          case DOM_FORM_CONTROL_TYPE_TEXT_AREA:
            editable = true;
            break;
          default:
            break;
        }
      }
      if (editable && node->GetElementAttribute("id").ToString() == "dew-focus-handler") {
        editable = false;
      }
    }
    // A video or audio element has the focus, or a player holding one (YouTube focuses its player, which holds the
    // video): the plain keys are its (Space and ↑ ↓ play / pause and change the volume, as in Chrome and Safari).
    const bool media = !editable && node && node->IsElement() && FocusedNodeIsMedia(node);
    const std::string key = frame->GetIdentifier().ToString();
    if (!frame->IsMain() && editable && node && node->IsFormControlElement() && browser) {
      const auto armed_it = armed_subframe_fields_.find(key);
      const bool needs_arm =
          armed_it == armed_subframe_fields_.end() || !armed_it->second || !armed_it->second->IsValid();
      if (needs_arm && !RunsWithoutDewAtLoadStart(browser, frame)) {
        if (NativeSubframeBootstrapActive()) {
          uint64_t hi = 0, lo = 0;
          if (ParseFrameTokenHex(key, &hi, &lo)) {
            const auto& nb = NativeBootstrap();
            const bool recent_user = nb.recent_input && nb.recent_input(hi, lo, 1000) == 1;
            if (recent_user || (FocusedControlIsCandidateExport() && FocusedControlIsCandidateExport()(hi, lo))) {
              ArmSubframeFields(browser->GetIdentifier(), frame, "focusin", /*replay_focusin=*/true);
            }
          }
        } else if (NativePasskeyGateActive() && context_created_.find(key) == context_created_.end()) {
          // A script-free subframe skipped eager V8 context creation in OnLoadStart; realize it on first focus of a form
          // control, evaluate field scripts directly, and notify Dew's handlers without dispatching a second DOM focusin.
          eager_fields_on_context_created_.insert(key);
          CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
          eager_fields_on_context_created_.erase(key);
          if (ctx && ctx->IsValid() && ctx->Enter()) {
            NotifyActiveFocusInEnteredContext(key, ctx);
            ctx->Exit();
          }
        }
      }
    }
    const int state = (editable ? 1 : 0) | (media ? 2 : 0);
    auto it = focus_.find(key);
    if (it != focus_.end() && it->second == state) {
      return;
    }
    focus_[key] = state;
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgFocus);
    msg->GetArgumentList()->SetBool(0, editable);
    msg->GetArgumentList()->SetBool(1, media);
    frame->SendProcessMessage(PID_BROWSER, msg);
  }

  static bool IsMediaTag(const CefRefPtr<CefDOMNode>& node) {
    if (!node || !node->IsElement()) {
      return false;
    }
    const std::string tag = node->GetElementTagName().ToString();
    return strcasecmp(tag.c_str(), "video") == 0 || strcasecmp(tag.c_str(), "audio") == 0;
  }

  static bool IsRootTag(const CefRefPtr<CefDOMNode>& node) {
    const std::string tag = node->GetElementTagName().ToString();
    return strcasecmp(tag.c_str(), "body") == 0 || strcasecmp(tag.c_str(), "html") == 0;
  }

  static int64_t BoxArea(const CefRect& r) {
    return r.width > 0 && r.height > 0 ? int64_t(r.width) * r.height : 0;
  }

  static int64_t BoxOverlap(const CefRect& a, const CefRect& b) {
    const int x0 = std::max(a.x, b.x), y0 = std::max(a.y, b.y);
    const int x1 = std::min(a.x + a.width, b.x + b.width), y1 = std::min(a.y + a.height, b.y + b.height);
    return x1 > x0 && y1 > y0 ? int64_t(x1 - x0) * (y1 - y0) : 0;
  }

  /// The element children of `node`, pushed so the last pushed (popped first) is the first child: a walk in document
  /// order.
  static void PushElementChildren(const CefRefPtr<CefDOMNode>& node, std::vector<CefRefPtr<CefDOMNode>>* stack) {
    const size_t start = stack->size();
    for (CefRefPtr<CefDOMNode> c = node->GetFirstChild(); c; c = c->GetNextSibling()) {
      if (c->IsElement()) {
        stack->push_back(c);
      }
    }
    std::reverse(stack->begin() + start, stack->end());
  }

  /// Under `root` (its descendant elements in document order, `*budget` of them at most, shared): a video or audio drawn
  /// under at least half of `box` (`area` its area). A hidden one (no box: an `<audio>` for a chat's sounds) never is.
  /// Document order finds a player's video first: it comes before the player's menus and overlays (YouTube's
  /// `.html5-video-container` is `#movie_player`'s first child).
  static bool MediaUnder(const CefRefPtr<CefDOMNode>& root, const CefRect& box, int64_t area, int* budget) {
    std::vector<CefRefPtr<CefDOMNode>> stack;
    PushElementChildren(root, &stack);
    while (!stack.empty() && (*budget)-- > 0) {
      CefRefPtr<CefDOMNode> n = stack.back();
      stack.pop_back();
      if (IsMediaTag(n) && BoxOverlap(n->GetElementBounds(), box) * 2 >= area) {
        return true;
      }
      PushElementChildren(n, &stack);
    }
    return false;
  }

  /// The focused element is a video or audio element, is inside one, or is mostly drawn over a visible one: a player's
  /// box (YouTube's `#movie_player`, which the video fills) or a control on top of the video (its play button, its
  /// progress bar). The video is looked for under the focused element and a few of its ancestors. Never the page's body
  /// or root, nor a box the video fills only a small part of (a page-wide wrapper a site focuses on a click: a small
  /// muted video in it doesn't count). A focus inside a shadow root isn't followed out of it: a `<video controls>`' own
  /// buttons (Space pressed there doesn't reach the page in this engine, so Dew keeps it) and a web component's. The
  /// walks are bounded: a couple of thousand nodes.
  static bool FocusedNodeIsMedia(const CefRefPtr<CefDOMNode>& node) {
    if (IsRootTag(node)) {
      return false;
    }
    int depth = 0;
    for (CefRefPtr<CefDOMNode> n = node; n && depth < 256; n = n->GetParent(), ++depth) {
      if (!n->IsElement() || IsRootTag(n)) {
        break;  // a shadow root, or the page's body
      }
      if (IsMediaTag(n)) {
        return true;
      }
    }
    const CefRect box = node->GetElementBounds();
    const int64_t area = BoxArea(box);
    if (area == 0) {
      return false;
    }
    int budget = 2000;
    int up = 0;
    for (CefRefPtr<CefDOMNode> n = node; n && n->IsElement() && !IsRootTag(n) && up < 8; n = n->GetParent(), ++up) {
      if (MediaUnder(n, box, area, &budget)) {
        return true;
      }
    }
    return false;
  }

  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override {
    const std::string name = message->GetName().ToString();
    if (name == kMsgScripts) {
      BrowserData& d = browsers_[browser->GetIdentifier()];
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const int version = args->GetInt(0);
      if (version > d.version) {
        d.version = version;
        d.scripts = SharedScripts(version, args->GetList(1));
        UpdateNativeFormSignal();
        if (NativeBrokenLinkRepairActive() || NativePrintHoldActive()) {
          PushBrowserNativeHooks(browser);
        }
      }
      return true;
    }
    if (name == kMsgMainFrameRate) {
      SetMainFrameFullRate(dew::RendererMainFrameFullRate(message->GetArgumentList()->GetBool(0), IsPdfRenderer()));
      return true;
    }
    if (name == kMsgDrmWatch) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const bool on = args->GetBool(0);
      const bool is_toggle = args->GetSize() > 1 && args->GetBool(1);
      browsers_[browser->GetIdentifier()].drm_watch = on ? 1 : 0;
      // A document that started before the flag came (it's sent at frame attach and on a toggle): told now.
      if (frame) {
        const std::string fkey = frame->GetIdentifier().ToString();
        auto it = media_controls_.find(fkey);
        if (it != media_controls_.end()) {
          MediaControl control = it->second;
          if (control.context->IsValid() && control.context->Enter()) {
            control.act->ExecuteFunction(nullptr, {CefV8Value::CreateString("drmwatch"), CefV8Value::CreateString(on ? "1" : "0")});
            control.context->Exit();
          }
        } else if (on) {
          auto pit = pending_media_.find(fkey);
          if (pit != pending_media_.end()) {
            CefRefPtr<CefV8Context> ctx = pit->second;
            // The document's media keeper is waiting with its functions in place (AudioNode.connect,
            // MediaKeys.createSession, navigator.mediaSession): it arms itself, restoring them first, and its
            // `armMedia` installs the full observer with the watch just set. The full observer installed over the
            // keeper's functions wrapped them as the page's own, and the two called each other without end on the
            // page's first Web Audio connect (Cloudflare Turnstile's check in Dashlane's chrome.tabs.create tab).
            auto ait = keeper_arms_.find(fkey);
            if (ait != keeper_arms_.end() && ait->second.context->IsSame(ctx)) {
              CefRefPtr<CefV8Value> arm = ait->second.arm;
              keeper_arms_.erase(ait);
              if (ctx->IsValid() && ctx->Enter()) {
                arm->ExecuteFunction(nullptr, {});
                ctx->Exit();
              }
            } else {
              pending_media_.erase(pit);
              if (ctx && ctx->IsValid() && ctx->Enter()) {
                InstallFullMediaObserver(ctx, fkey, nullptr, new Bridge(), /*from_keeper=*/false,
                                         /*native_media_hook=*/NativeMediaWakeActive(), /*drm_watch=*/true);
                ctx->Exit();
              }
            }
          } else if (is_toggle && NativeMediaWakeActive() && !kNoMediaObserver &&
                     !RunsWithoutDewAtLoadStart(browser, frame)) {
            const std::string url = frame->GetURL().ToString();
            if (IsWeb(url) || IsBlankFrameOfWebPage(frame)) {
              ArmFrameMedia(browser->GetIdentifier(), frame, /*drm_watch=*/true);
            }
          }
        }
      }
      return true;
    }
    if (name == kMsgShown) {
      const bool shown = message->GetArgumentList()->GetBool(0);
      const int bid = browser->GetIdentifier();
      const int val = shown ? 1 : 0;
      const bool changed = browsers_[bid].shown != val;
      browsers_[bid].shown = val;
      if (NativePrintHoldActive()) {
        if (frame) {
          PushFrameShown(frame->GetIdentifier().ToString(), val);
        }
        if (changed) {
          PushBrowserShown(browser, val);
        }
      } else if (frame && shown) {
        PageShownChanged(frame);
      }
      if (changed && shown) {
        FlushDeferredSubframeWakesForBrowser(browser, bid);
      }
      return true;
    }
    if (name == kMsgNoDew) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const int id = args->GetSize() > 1 ? args->GetInt(1) : browser->GetIdentifier();
      const std::string site = args->GetString(0).ToString();
      if (site.empty()) {
        no_dew_sites_.erase(id);
      } else {
        no_dew_sites_[id] = site;
        // Retire helper-owned field/reset hooks immediately when "Run without Dew" turns on, independent of native
        // broken-link/print bootstrap flags, so a rewrite before reload commits cannot rebind old scripts.
        auto retireBrowserFields = [this](CefRefPtr<CefBrowser> b) {
          if (!b) {
            return;
          }
          std::vector<CefString> ids;
          b->GetFrameIdentifiers(ids);
          for (const auto& fid : ids) {
            CefRefPtr<CefFrame> f = b->GetFrameByIdentifier(fid);
            if (!f || !f->IsValid()) {
              continue;
            }
            if (RunsWithoutDewAtLoadStart(b, f)) {
              const std::string fk = fid.ToString();
              EraseFieldsHooks(fk);
              ErasePendingFields(fk);
              armed_subframe_fields_.erase(fk);
              EraseDeferredSubframeWake(fk);
            }
          }
        };
        auto lit = live_browsers_.find(id);
        if (lit != live_browsers_.end()) {
          for (const auto& b : lit->second) {
            retireBrowserFields(b);
          }
        } else {
          retireBrowserFields(browser);
        }
      }
      if (NativeBrokenLinkRepairActive() || NativePrintHoldActive()) {
        auto lit = live_browsers_.find(id);
        if (lit != live_browsers_.end()) {
          for (const auto& b : lit->second) {
            PushBrowserNativeHooks(b);
          }
        } else {
          PushBrowserNativeHooks(browser);
        }
      }
      return true;
    }
    if (name == kMsgSpeculativePreload) {
      browsers_[browser->GetIdentifier()].speculative_preload = message->GetArgumentList()->GetBool(0) ? 1 : 0;
      return true;
    }
    if (name == kMsgArmSubframe) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      if (frame && !frame->IsMain()) {
        const bool armed = ArmSubframeFields(browser->GetIdentifier(), frame, "ancestor", /*replay_focusin=*/false);
        if (args && args->GetSize() >= 2) {
          CefRefPtr<CefProcessMessage> ack = CefProcessMessage::Create(kMsgArmSubframeAck);
          ack->GetArgumentList()->SetInt(0, args->GetInt(0));
          ack->GetArgumentList()->SetString(1, args->GetString(1));
          ack->GetArgumentList()->SetBool(2, armed);
          frame->SendProcessMessage(PID_BROWSER, ack);
        }
      }
      return true;
    }
    if (name == kMsgAncestorsArmed) {
      if (frame && !frame->IsMain() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        const std::string fkey = frame->GetIdentifier().ToString();
        auto hit = fields_hooks_.find(fkey);
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (hit != fields_hooks_.end() && hit->second.context && ctx && ctx->IsValid() &&
            hit->second.context->IsSame(ctx) && ctx->Enter()) {
          FieldsHooks h = hit->second;
          if (h.passwords_repost && h.passwords_repost->IsFunction()) {
            h.passwords_repost->ExecuteFunction(h.passwords_obj, {});
          }
          if (h.autofill_repost && h.autofill_repost->IsFunction()) {
            h.autofill_repost->ExecuteFunction(h.autofill_obj, {});
          }
          ctx->Exit();
        }
      }
      return true;
    }
    if (name == kMsgMediaControl) {
      // The player card's button, for this frame's document of the moment (kMediaObserver's control).
      auto it = frame ? media_controls_.find(frame->GetIdentifier().ToString()) : media_controls_.end();
      if (it != media_controls_.end()) {
        MediaControl control = it->second;
        if (control.context->IsValid() && control.context->Enter()) {
          control.act->ExecuteFunction(nullptr, {CefV8Value::CreateString(message->GetArgumentList()->GetString(0)),
                                                 CefV8Value::CreateString(message->GetArgumentList()->GetString(1))});
          control.context->Exit();
        } else {
          media_controls_.erase(it);
        }
      }
      return true;
    }
    if (name == kMsgPopupTarget) {
      BrowserData& d = browsers_[browser->GetIdentifier()];
      d.popup_target_tab = message->GetArgumentList()->GetInt(0);
      d.popup_target_window = message->GetArgumentList()->GetInt(1);
      return true;
    }
    if (name == kMsgContent && frame) {
      // The engine asks, for its generation of the main frame's document, to hear once that document has reached
      // DOMContentLoaded: now if it has, else when it does. A frame this renderer didn't see commit isn't answered.
      auto it = content_.find(frame->GetIdentifier().ToString());
      if (it != content_.end()) {
        if (it->second.loaded) {
          SendMainContent(frame, message->GetArgumentList()->GetInt(0));
        } else {
          it->second.waiting = message->GetArgumentList()->GetInt(0);
        }
      }
      return true;
    }
    if (name == kMsgPing && frame) {
      CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgPing);
      reply->GetArgumentList()->SetInt(0, message->GetArgumentList()->GetInt(0));
      reply->GetArgumentList()->SetInt(1, static_cast<int>(getpid()));
      frame->SendProcessMessage(PID_BROWSER, reply);
      return true;
    }
    if (name == kMsgResizeAck && frame) {
      const int seq = message->GetArgumentList()->GetInt(0);
      bool scheduled = false;
      if (frame->IsValid() && frame->IsMain() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && ctx->Enter()) {
          CefRefPtr<CefV8Value> global = ctx->GetGlobal();
          CefRefPtr<CefV8Value> raf = global ? global->GetValue("requestAnimationFrame") : nullptr;
          if (raf && raf->IsFunction()) {
            // One animation frame plus a zero-delay macrotask: the rAF runs right before Blink's synchronous
            // style/layout/paint/commit pass for the resized viewport, and setTimeout(0) fires immediately after that
            // BeginMainFrame commits to the compositor (avoiding an extra 16.7 ms vsync wait on 60 Hz displays while
            // still naturally waiting out slow layouts on heavy pages).
            CefRefPtr<PrintHoldNative> step1 = new PrintHoldNative([seq](const CefV8ValueList&) -> CefRefPtr<CefV8Value> {
              CefRefPtr<CefV8Context> cur = CefV8Context::GetCurrentContext();
              CefRefPtr<CefV8Value> win = cur ? cur->GetGlobal() : nullptr;
              CefRefPtr<CefV8Value> set_timeout = win ? win->GetValue("setTimeout") : nullptr;
              if (set_timeout && set_timeout->IsFunction()) {
                CefRefPtr<PrintHoldNative> step2 = new PrintHoldNative([seq](const CefV8ValueList&) -> CefRefPtr<CefV8Value> {
                  CefRefPtr<CefV8Context> cur2 = CefV8Context::GetCurrentContext();
                  CefRefPtr<CefFrame> f2 = cur2 ? cur2->GetFrame() : nullptr;
                  if (f2 && f2->IsValid()) {
                    CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgResizeAck);
                    reply->GetArgumentList()->SetInt(0, seq);
                    reply->GetArgumentList()->SetBool(1, true);
                    f2->SendProcessMessage(PID_BROWSER, reply);
                  }
                  return nullptr;
                });
                if (set_timeout->ExecuteFunction(
                        win, {CefV8Value::CreateFunction("dewResizeAck2", step2), CefV8Value::CreateInt(0)})) {
                  return nullptr;
                }
              }
              CefRefPtr<CefFrame> f1 = cur ? cur->GetFrame() : nullptr;
              if (f1 && f1->IsValid()) {
                CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgResizeAck);
                reply->GetArgumentList()->SetInt(0, seq);
                reply->GetArgumentList()->SetBool(1, true);
                f1->SendProcessMessage(PID_BROWSER, reply);
              }
              return nullptr;
            });
            scheduled = raf->ExecuteFunction(global, {CefV8Value::CreateFunction("dewResizeAck1", step1)}) != nullptr;
          }
          ctx->Exit();
        }
      }
      if (!scheduled) {
        CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgResizeAck);
        reply->GetArgumentList()->SetInt(0, seq);
        reply->GetArgumentList()->SetBool(1, false);
        frame->SendProcessMessage(PID_BROWSER, reply);
      }
      return true;
    }
    if (name == kMsgProcess && frame) {
      // Which renderer process this frame lives in (the browser counts a page's processes: its iframes' too).
      CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgProcess);
      reply->GetArgumentList()->SetInt(0, message->GetArgumentList()->GetInt(0));
      reply->GetArgumentList()->SetInt(1, static_cast<int>(getpid()));
      frame->SendProcessMessage(PID_BROWSER, reply);
      return true;
    }
    if (name == kMsgPageWidthFit && source_process == PID_BROWSER) {
      // Developer mode's "Run this page without Dew": no width fit's script in the page (it fits nothing then).
      if (frame && frame->IsMain() && RunsWithoutDewAtLoadStart(browser, frame)) {
        CefRefPtr<CefListValue> args = message->GetArgumentList();
        if (args && args->GetSize() >= 2 && args->GetInt(1)) {
          SendWidthFit(frame, args->GetInt(0), args->GetInt(1));  // "not measured", as for a page without a context
        }
        return true;
      }
      HandleWidthFit(frame, message->GetArgumentList());
      return true;
    }
    if (name == kMsgLangSample && frame) {
      const int query = message->GetArgumentList()->GetInt(0);
      bool ok = false;
      std::string text;
      // Without Dew (developer mode): no sample read in the page; the answer says none.
      if (frame->IsValid() && frame->IsMain() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && ctx->Enter()) {
          CefRefPtr<CefV8Value> retval;
          CefRefPtr<CefV8Exception> exc;
          if (ctx->Eval(kLangSampleScript, "dew-internal://lang-sample", 1, retval, exc) && retval &&
              retval->IsString()) {
            ok = true;
            text = retval->GetStringValue().ToString();
          }
          ctx->Exit();
        }
      }
      CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgLangSample);
      reply->GetArgumentList()->SetInt(0, query);
      reply->GetArgumentList()->SetBool(1, ok);
      reply->GetArgumentList()->SetString(2, text);
      frame->SendProcessMessage(PID_BROWSER, reply);
      return true;
    }
    if (name == kMsgInstallFieldScript && frame) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const int query = (args && args->GetSize() >= 1) ? args->GetInt(0) : 0;
      if (args && args->GetSize() >= 5 && frame->IsValid() && frame->IsMain() &&
          !RunsWithoutDewAtLoadStart(browser, frame)) {
        const std::string script_name = args->GetString(1).ToString();
        const std::string prelude_name = args->GetString(2).ToString();
        const std::string prelude_source = args->GetString(3).ToString();
        const std::string source = args->GetString(4).ToString();
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && !RunsWithoutDew(browser, frame, ctx) && ctx->Enter()) {
          const std::string fkey = frame->GetIdentifier().ToString();
          const std::string sec_origin = LookupContextSecurityOrigin(fkey, ctx);
          if (!sec_origin.empty()) {
            (void)EnsureDewBridge(browser, frame, ctx);
            // If kFrameBootstrap still has an unarmed pending entry on this frame, arm it first so stand-in properties
            // and bootstrap listeners are retired cleanly before installing an on-demand field script.
            if (pending_fields_.find(fkey) != pending_fields_.end()) {
              auto hit = fields_hooks_.find(fkey);
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.bootstrap_arm && hit->second.bootstrap_arm->IsFunction()) {
                CefRefPtr<CefV8Value> arm_fn = hit->second.bootstrap_arm;
                arm_fn->ExecuteFunction(nullptr, {CefV8Value::CreateString("install")});
              }
            }
            BeginFieldsInstall(fkey, ctx);
            bool any_installed = false;
            bool prelude_ok = true;
            if (!prelude_name.empty() && !prelude_source.empty() && !HasFieldScriptHook(fkey, ctx, prelude_name)) {
              CefRefPtr<CefV8Value> ret;
              CefRefPtr<CefV8Exception> exc;
              const bool eval_ok = ctx->Eval(prelude_source, "dew-user-script://" + prelude_name, 1, ret, exc) && !exc;
              if (eval_ok) {
                CaptureFieldScriptHooks(fkey, ctx, prelude_name, ret);
              }
              if (eval_ok && (!IsKnownFieldScript(prelude_name) || HasFieldScriptHook(fkey, ctx, prelude_name))) {
                any_installed = true;
              } else {
                prelude_ok = false;
              }
            }
            if (prelude_ok && !source.empty() && !HasFieldScriptHook(fkey, ctx, script_name)) {
              CefRefPtr<CefV8Value> ret;
              CefRefPtr<CefV8Exception> exc;
              const bool eval_ok = EvalFieldScript(ctx, fkey, script_name, source, ret, exc);
              if (eval_ok) {
                CaptureFieldScriptHooks(fkey, ctx, script_name, ret);
              }
              if (eval_ok && (!IsKnownFieldScript(script_name) || HasFieldScriptHook(fkey, ctx, script_name))) {
                any_installed = true;
              }
            }
            EndFieldsInstall(fkey, ctx, any_installed || HasAnyFieldHooks(fkey, ctx));
          }
          ctx->Exit();
        }
      }
      CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgInstallFieldScript);
      reply->GetArgumentList()->SetInt(0, query);
      frame->SendProcessMessage(PID_BROWSER, reply);
      return true;
    }
    if (name == kMsgPasswordStream && frame) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const int query = (args && args->GetSize() >= 1) ? args->GetInt(0) : 0;
      bool ok = false;
      std::string out_token;
      if (frame->IsValid() && frame->IsMain() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && !RunsWithoutDew(browser, frame, ctx) && ctx->Enter()) {
          const std::string fkey = frame->GetIdentifier().ToString();
          const std::string sec_origin = LookupContextSecurityOrigin(fkey, ctx);
          if (!sec_origin.empty()) {
            if (pending_fields_.find(fkey) != pending_fields_.end()) {
              auto hit = fields_hooks_.find(fkey);
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.bootstrap_arm && hit->second.bootstrap_arm->IsFunction()) {
                CefRefPtr<CefV8Value> arm_fn = hit->second.bootstrap_arm;
                arm_fn->ExecuteFunction(nullptr, {CefV8Value::CreateString("dispatch")});
              }
            }
            auto hit = fields_hooks_.find(fkey);
            if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                hit->second.passwords_dispatch && hit->second.passwords_agent_stream && hit->second.passwords_stream_ok) {
              // Copy V8 handles and stream_gen before calling into V8 (documentElement getter or JS calls can detach
              // the frame and erase fields_hooks_[fkey]).
              CefRefPtr<CefV8Value> agent_stream_fn = hit->second.passwords_agent_stream;
              CefRefPtr<CefV8Value> stream_ok_fn = hit->second.passwords_stream_ok;
              const uint64_t saved_gen = hit->second.stream_gen;
              CefRefPtr<CefV8Value> js_stream_val = agent_stream_fn->ExecuteFunction(nullptr, {});
              CefRefPtr<CefV8Value> intact = stream_ok_fn->ExecuteFunction(nullptr, {});
              CefRefPtr<CefV8Value> global = ctx->GetGlobal();
              CefRefPtr<CefV8Value> doc = global ? global->GetValue("document") : nullptr;
              CefRefPtr<CefV8Value> doc_el = (doc && doc->IsObject()) ? doc->GetValue("documentElement") : nullptr;
              hit = fields_hooks_.find(fkey);
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.stream_gen == saved_gen &&
                  intact && intact->IsBool() && intact->GetBoolValue() &&
                  js_stream_val && js_stream_val->IsString() && doc_el && doc_el->IsObject()) {
                const std::string js_stream = js_stream_val->GetStringValue().ToString();
                if (!js_stream.empty()) {
                  const std::string gen_prefix = std::to_string(hit->second.stream_gen) + ":";
                  const bool same_doc = hit->second.stream_doc_el && hit->second.stream_doc_el->IsSame(doc_el);
                  const bool same_gen = hit->second.native_stream_token.rfind(gen_prefix, 0) == 0;
                  const size_t last_colon = hit->second.native_stream_token.rfind(':');
                  const bool same_js = last_colon != std::string::npos &&
                                       hit->second.native_stream_token.substr(last_colon + 1) == js_stream;
                  if (!same_doc || !same_gen || !same_js || hit->second.native_stream_token.empty()) {
                    hit->second.stream_doc_el = doc_el;
                    hit->second.native_stream_token = gen_prefix + NativeRandomHex(16) + ":" + js_stream;
                  }
                  out_token = hit->second.native_stream_token;
                  ok = true;
                }
              }
            }
          }
          ctx->Exit();
        }
      }
      CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgPasswordStream);
      CefRefPtr<CefListValue> rargs = reply->GetArgumentList();
      rargs->SetInt(0, query);
      rargs->SetBool(1, ok);
      rargs->SetString(2, out_token);
      frame->SendProcessMessage(PID_BROWSER, reply);
      return true;
    }
    if (name == kMsgPasswordDispatch && frame) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const int query = (args && args->GetSize() >= 1) ? args->GetInt(0) : 0;
      bool ok = false;
      bool dispatched = false;
      bool defer_reply = false;
      std::string out_json;
      bool needs_rebind = false;
      std::string rebind_fkey;
      uint64_t deadline_ns = 0;
      if (args && args->GetSize() >= 7) {
        const std::string ds = args->GetString(6).ToString();
        if (!ds.empty()) {
          char* end = nullptr;
          deadline_ns = std::strtoull(ds.c_str(), &end, 10);
          if (!end || *end != '\0') {
            deadline_ns = 1;  // malformed deadline -> treat as expired
          }
        }
      }
      const bool within_deadline = (deadline_ns == 0) || (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <= deadline_ns);
      if (within_deadline && args && args->GetSize() >= 7 && frame->IsValid() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        const std::string payload_json = args->GetString(1).ToString();
        const std::string req_token = args->GetString(2).ToString();
        const std::string req_frame_origin = args->GetString(3).ToString();
        const std::string req_doc_nonce = args->GetString(5).ToString();
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && !RunsWithoutDew(browser, frame, ctx) && ctx->Enter()) {
          const std::string fkey = frame->GetIdentifier().ToString();
          const std::string sec_origin = LookupContextSecurityOrigin(fkey, ctx);
          auto hit = fields_hooks_.find(fkey);
          if (!sec_origin.empty() && sec_origin == req_frame_origin && hit != fields_hooks_.end() &&
              hit->second.context && hit->second.context->IsSame(ctx) && hit->second.passwords_dispatch &&
              hit->second.passwords_dispatch->IsFunction()) {
            CefRefPtr<CefValue> parsed = CefParseJSON(payload_json, JSON_PARSER_RFC);
            CefRefPtr<CefDictionaryValue> dict =
                (parsed && parsed->GetType() == VTYPE_DICTIONARY) ? parsed->GetDictionary() : nullptr;
            const std::string action =
                (dict && dict->HasKey("action") && dict->GetType("action") == VTYPE_STRING)
                    ? dict->GetString("action").ToString()
                    : "";
            const std::string target_origin =
                (dict && dict->HasKey("targetOrigin") && dict->GetType("targetOrigin") == VTYPE_STRING)
                    ? dict->GetString("targetOrigin").ToString()
                    : "";
            const bool nonce_ok =
                req_token.empty() ||
                (!req_doc_nonce.empty() && req_doc_nonce == hit->second.doc_stream_nonce);
            bool allowed = dict != nullptr && !action.empty() && target_origin == req_frame_origin && nonce_ok;
            std::string js_stream_arg;
            if (allowed && action == "fill") {
              // Bind every secret fill (both reported-token and unreported-form) to the same live document stream:
              // renderer-owned doc_stream_nonce + unchanged documentElement + intact private document listener canary.
              // Reacquire fields_hooks_[fkey] after EVERY V8 property read or callback to prevent teardown UAF.
              allowed = false;
              const uint64_t saved_gen = hit->second.stream_gen;
              CefRefPtr<CefV8Value> stream_ok_fn = hit->second.passwords_stream_ok;
              CefRefPtr<CefV8Value> global = ctx->GetGlobal();
              CefRefPtr<CefV8Value> doc = global ? global->GetValue("document") : nullptr;
              CefRefPtr<CefV8Value> doc_el = (doc && doc->IsObject()) ? doc->GetValue("documentElement") : nullptr;
              hit = fields_hooks_.find(fkey);
              bool stream_valid = false;
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.stream_gen == saved_gen &&
                  doc_el && doc_el->IsObject() && hit->second.stream_doc_el &&
                  hit->second.stream_doc_el->IsSame(doc_el) && stream_ok_fn && stream_ok_fn->IsFunction()) {
                CefRefPtr<CefV8Value> intact = stream_ok_fn->ExecuteFunction(nullptr, {});
                hit = fields_hooks_.find(fkey);
                if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                    hit->second.stream_gen == saved_gen &&
                    hit->second.stream_doc_el && hit->second.stream_doc_el->IsSame(doc_el) &&
                    intact && intact->IsBool() && intact->GetBoolValue() &&
                    (req_token.empty() || (!req_doc_nonce.empty() && req_doc_nonce == hit->second.doc_stream_nonce))) {
                  stream_valid = true;
                }
              }
              if (!stream_valid) {
                if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx)) {
                  needs_rebind = true;
                  rebind_fkey = fkey;
                }
              } else if (req_token.empty()) {
                const std::string req_stream =
                    (dict->HasKey("streamToken") && dict->GetType("streamToken") == VTYPE_STRING)
                        ? dict->GetString("streamToken").ToString()
                        : "";
                const std::string gen_prefix = std::to_string(hit->second.stream_gen) + ":";
                const size_t last_colon = req_stream.rfind(':');
                if (frame->IsMain() && !req_stream.empty() && req_stream == hit->second.native_stream_token &&
                    req_stream.rfind(gen_prefix, 0) == 0 && last_colon != std::string::npos &&
                    last_colon + 1 < req_stream.size()) {
                  js_stream_arg = req_stream.substr(last_colon + 1);
                  allowed = true;
                }
              } else {
                allowed = true;
              }
            }
            if (allowed && (deadline_ns == 0 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <= deadline_ns)) {
              hit = fields_hooks_.find(fkey);
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.passwords_dispatch && hit->second.passwords_dispatch->IsFunction()) {
                FieldsHooks h = hit->second;
                auto strOrNull = [&](const char* k) -> CefRefPtr<CefV8Value> {
                  if (dict->HasKey(k) && dict->GetType(k) == VTYPE_STRING) {
                    return CefV8Value::CreateString(dict->GetString(k));
                  }
                  return CefV8Value::CreateNull();
                };
                auto boolOrNull = [&](const char* k) -> CefRefPtr<CefV8Value> {
                  if (dict->HasKey(k) && dict->GetType(k) == VTYPE_BOOL) {
                    return CefV8Value::CreateBool(dict->GetBool(k));
                  }
                  return CefV8Value::CreateNull();
                };
                auto intOrNull = [&](const char* k) -> CefRefPtr<CefV8Value> {
                  if (dict->HasKey(k) && dict->GetType(k) == VTYPE_INT) {
                    return CefV8Value::CreateInt(dict->GetInt(k));
                  }
                  return CefV8Value::CreateNull();
                };
                std::shared_ptr<PendingSubmitReply> pending_submit;
                CefRefPtr<CefV8Value> submit_done_fn = CefV8Value::CreateNull();
                if (action == "fill" && query > 0) {
                  pending_submit = std::make_shared<PendingSubmitReply>();
                  pending_submit->frame = frame;
                  pending_submit->context = ctx;
                  pending_submit->query = query;
                  submit_done_fn = CefV8Value::CreateFunction(
                      "dewSubmitDone",
                      new SubmitDoneFn(pending_submit, [this, fkey](PendingSubmitReply* raw) {
                        RemovePendingSubmitReply(fkey, raw);
                      }));
                }
                CefV8ValueList v8_args;
                v8_args.reserve(17);
                v8_args.push_back(CefV8Value::CreateString(action));
                v8_args.push_back(CefV8Value::CreateString(target_origin));
                v8_args.push_back(strOrNull("pageOrigin"));
                v8_args.push_back(CefV8Value::CreateString(req_token));
                v8_args.push_back(js_stream_arg.empty() ? CefV8Value::CreateNull()
                                                        : CefV8Value::CreateString(js_stream_arg));
                v8_args.push_back(strOrNull("username"));
                v8_args.push_back(strOrNull("password"));
                v8_args.push_back(strOrNull("code"));
                v8_args.push_back(boolOrNull("showing"));
                v8_args.push_back(boolOrNull("highlighted"));
                v8_args.push_back(intOrNull("seq"));
                v8_args.push_back(boolOrNull("agent"));
                v8_args.push_back(boolOrNull("codeOnly"));
                v8_args.push_back(intOrNull("expectedFieldId"));
                v8_args.push_back(boolOrNull("fromFocus"));
                v8_args.push_back(CreateDeadlineCheckFn(deadline_ns));
                v8_args.push_back(submit_done_fn);
                dispatched = true;
                CefRefPtr<CefV8Value> res = h.passwords_dispatch->ExecuteFunction(nullptr, v8_args);
                if (res && !res->IsUndefined()) {
                  if (res->IsObject()) {
                    CefRefPtr<CefDictionaryValue> rdict = PasswordReplyToDict(res);
                    const bool submit_pending =
                        res->HasValue("submitPending") && res->GetValue("submitPending")->IsBool() &&
                        res->GetValue("submitPending")->GetBoolValue();
                    if (submit_pending && pending_submit) {
                      if (pending_submit->early_called) {
                        rdict->SetBool("submitted", pending_submit->early_submitted);
                        if (pending_submit->early_incomplete) {
                          rdict->SetBool("incomplete", true);
                          rdict->Remove("button");
                        }
                        out_json = PasswordReplyDictToJSON(rdict);
                        ok = true;
                      } else {
                        hit = fields_hooks_.find(fkey);
                        if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx)) {
                          pending_submit->base_dict = rdict;
                          pending_submit->armed = true;
                          pending_submit_replies_[fkey].push_back(pending_submit);
                          defer_reply = true;
                        } else {
                          rdict->SetBool("submitted", false);
                          rdict->SetBool("incomplete", true);
                          rdict->Remove("button");
                          out_json = PasswordReplyDictToJSON(rdict);
                          ok = true;
                        }
                      }
                    } else {
                      out_json = PasswordReplyDictToJSON(rdict);
                      ok = true;
                    }
                  } else {
                    out_json = "null";
                    ok = true;
                  }
                }
              }
            }
          }
          ctx->Exit();
        }
      }
      if (needs_rebind && !rebind_fkey.empty()) {
        (void)RebindFieldsForFrame(rebind_fkey);
      }
      if (!defer_reply) {
        if (!ok && !dispatched) {
          ok = true;
          out_json = "{\"user\":false,\"pass\":false,\"submitted\":false,\"notDispatched\":true}";
        }
        CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgPasswordDispatch);
        CefRefPtr<CefListValue> rargs = reply->GetArgumentList();
        rargs->SetInt(0, query);
        rargs->SetBool(1, ok);
        rargs->SetString(2, out_json);
        frame->SendProcessMessage(PID_BROWSER, reply);
      }
      return true;
    }
    if (name == kMsgAutofillDispatch && frame) {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      const int query = (args && args->GetSize() >= 1) ? args->GetInt(0) : 0;
      bool accepted = false;
      bool wrote = false;
      bool unanswered = false;
      bool needs_rebind = false;
      std::string rebind_fkey;
      uint64_t deadline_ns = 0;
      if (args && args->GetSize() >= 7) {
        const std::string ds = args->GetString(6).ToString();
        if (!ds.empty()) {
          char* end = nullptr;
          deadline_ns = std::strtoull(ds.c_str(), &end, 10);
          if (!end || *end != '\0') {
            deadline_ns = 1;
          }
        }
      }
      const bool within_deadline = (deadline_ns == 0) || (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <= deadline_ns);
      if (within_deadline && args && args->GetSize() >= 7 && frame->IsValid() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        const std::string payload_json = args->GetString(1).ToString();
        const std::string req_token = args->GetString(2).ToString();
        const std::string req_frame_origin = args->GetString(3).ToString();
        const std::string req_doc_nonce = args->GetString(5).ToString();
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && !RunsWithoutDew(browser, frame, ctx) && ctx->Enter()) {
          const std::string fkey = frame->GetIdentifier().ToString();
          const std::string sec_origin = LookupContextSecurityOrigin(fkey, ctx);
          auto hit = fields_hooks_.find(fkey);
          if (!sec_origin.empty() && sec_origin == req_frame_origin && !req_token.empty() && !req_doc_nonce.empty() &&
              hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
              hit->second.doc_stream_nonce == req_doc_nonce && hit->second.autofill_dispatch &&
              hit->second.autofill_dispatch->IsFunction()) {
            CefRefPtr<CefValue> parsed = CefParseJSON(payload_json, JSON_PARSER_RFC);
            CefRefPtr<CefDictionaryValue> dict =
                (parsed && parsed->GetType() == VTYPE_DICTIONARY) ? parsed->GetDictionary() : nullptr;
            const std::string action =
                (dict && dict->HasKey("action") && dict->GetType("action") == VTYPE_STRING)
                    ? dict->GetString("action").ToString()
                    : "";
            const std::string target_origin =
                (dict && dict->HasKey("targetOrigin") && dict->GetType("targetOrigin") == VTYPE_STRING)
                    ? dict->GetString("targetOrigin").ToString()
                    : "";
            bool allowed = dict != nullptr && !action.empty() && target_origin == req_frame_origin;
            if (allowed && action == "fill") {
              allowed = false;
              const uint64_t saved_gen = hit->second.stream_gen;
              CefRefPtr<CefV8Value> stream_ok_fn = hit->second.autofill_stream_ok;
              CefRefPtr<CefV8Value> global = ctx->GetGlobal();
              CefRefPtr<CefV8Value> doc = global ? global->GetValue("document") : nullptr;
              CefRefPtr<CefV8Value> doc_el = (doc && doc->IsObject()) ? doc->GetValue("documentElement") : nullptr;
              hit = fields_hooks_.find(fkey);
              bool stream_valid = false;
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.stream_gen == saved_gen && hit->second.doc_stream_nonce == req_doc_nonce &&
                  doc_el && doc_el->IsObject() && hit->second.autofill_stream_doc_el &&
                  hit->second.autofill_stream_doc_el->IsSame(doc_el) && stream_ok_fn && stream_ok_fn->IsFunction()) {
                CefRefPtr<CefV8Value> intact = stream_ok_fn->ExecuteFunction(nullptr, {});
                hit = fields_hooks_.find(fkey);
                if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                    hit->second.stream_gen == saved_gen && hit->second.doc_stream_nonce == req_doc_nonce &&
                    hit->second.autofill_stream_doc_el && hit->second.autofill_stream_doc_el->IsSame(doc_el) &&
                    intact && intact->IsBool() && intact->GetBoolValue()) {
                  stream_valid = true;
                }
              }
              if (!stream_valid) {
                if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx)) {
                  needs_rebind = true;
                  rebind_fkey = fkey;
                }
              } else {
                allowed = true;
              }
            }
            if (allowed && (deadline_ns == 0 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <= deadline_ns)) {
              hit = fields_hooks_.find(fkey);
              if (hit != fields_hooks_.end() && hit->second.context && hit->second.context->IsSame(ctx) &&
                  hit->second.doc_stream_nonce == req_doc_nonce && hit->second.autofill_dispatch &&
                  hit->second.autofill_dispatch->IsFunction()) {
                FieldsHooks h = hit->second;
                auto strOrNull = [&](const char* k) -> CefRefPtr<CefV8Value> {
                  if (dict->HasKey(k) && dict->GetType(k) == VTYPE_STRING) {
                    return CefV8Value::CreateString(dict->GetString(k));
                  }
                  return CefV8Value::CreateNull();
                };
                auto boolOrNull = [&](const char* k) -> CefRefPtr<CefV8Value> {
                  if (dict->HasKey(k) && dict->GetType(k) == VTYPE_BOOL) {
                    return CefV8Value::CreateBool(dict->GetBool(k));
                  }
                  return CefV8Value::CreateNull();
                };
                auto intOrNull = [&](const char* k) -> CefRefPtr<CefV8Value> {
                  if (dict->HasKey(k) && dict->GetType(k) == VTYPE_INT) {
                    return CefV8Value::CreateInt(dict->GetInt(k));
                  }
                  return CefV8Value::CreateNull();
                };
                CefV8ValueList v8_args;
                v8_args.push_back(CefV8Value::CreateString(action));
                v8_args.push_back(CefV8Value::CreateString(target_origin));
                v8_args.push_back(strOrNull("pageOrigin"));
                v8_args.push_back(CefV8Value::CreateString(req_token));
                v8_args.push_back(strOrNull("kind"));
                v8_args.push_back(boolOrNull("showing"));
                v8_args.push_back(intOrNull("seq"));
                v8_args.push_back(intOrNull("expectedFieldId"));
                v8_args.push_back(boolOrNull("companion"));
                v8_args.push_back(CreateDeadlineCheckFn(deadline_ns));
                CefRefPtr<CefV8Value> allowed_types_arg = CefV8Value::CreateNull();
                if (action == "fill" && dict->HasKey("allowedTypes") && dict->GetType("allowedTypes") == VTYPE_LIST) {
                  CefRefPtr<CefListValue> at_list = dict->GetList("allowedTypes");
                  if (at_list) {
                    std::string joined;
                    const size_t n = std::min<size_t>(at_list->GetSize(), 64);
                    for (size_t i = 0; i < n; ++i) {
                      if (at_list->GetType(i) == VTYPE_STRING) {
                        const std::string t = at_list->GetString(i).ToString();
                        if (!t.empty() && t.find(',') == std::string::npos) {
                          if (!joined.empty()) joined.push_back(',');
                          joined.append(t);
                        }
                      }
                    }
                    allowed_types_arg = CefV8Value::CreateString(joined);
                  }
                }
                v8_args.push_back(allowed_types_arg);
                if (action == "fill" && dict->HasKey("values") && dict->GetType("values") == VTYPE_DICTIONARY) {
                  CefRefPtr<CefDictionaryValue> vals = dict->GetDictionary("values");
                  if (vals) {
                    CefDictionaryValue::KeyList keys;
                    vals->GetKeys(keys);
                    for (const auto& k : keys) {
                      if (vals->GetType(k) != VTYPE_LIST) {
                        continue;
                      }
                      CefRefPtr<CefListValue> list = vals->GetList(k);
                      if (!list) {
                        continue;
                      }
                      const size_t n = std::min<size_t>(list->GetSize(), 4);
                      for (size_t i = 0; i < n; ++i) {
                        if (list->GetType(i) == VTYPE_STRING) {
                          v8_args.push_back(CefV8Value::CreateString(k));
                          v8_args.push_back(CefV8Value::CreateString(list->GetString(i)));
                        }
                      }
                    }
                  }
                }
                CefRefPtr<CefV8Value> res = h.autofill_dispatch->ExecuteFunction(nullptr, v8_args);
                if (h.autofill_dispatch->HasException()) {
                  h.autofill_dispatch->ClearException();
                  unanswered = true;
                } else if (res && res->IsObject() && res->HasValue("accepted")) {
                  CefRefPtr<CefV8Value> a = res->GetValue("accepted");
                  CefRefPtr<CefV8Value> w = res->HasValue("wrote") ? res->GetValue("wrote") : nullptr;
                  if (a && a->IsBool() && (!w || w->IsBool())) {
                    accepted = a->GetBoolValue();
                    wrote = w ? w->GetBoolValue() : false;
                  } else {
                    unanswered = true;
                  }
                } else if (res && res->IsBool()) {
                  accepted = res->GetBoolValue();
                  wrote = accepted;
                } else {
                  unanswered = true;
                }
              }
            }
          }
          ctx->Exit();
        }
      }
      if (needs_rebind && !rebind_fkey.empty()) {
        (void)RebindFieldsForFrame(rebind_fkey);
      }
      if (query > 0) {
        CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create(kMsgAutofillDispatch);
        CefRefPtr<CefListValue> rargs = reply->GetArgumentList();
        rargs->SetInt(0, query);
        rargs->SetBool(1, accepted);
        rargs->SetBool(2, wrote);
        rargs->SetBool(3, unanswered);
        frame->SendProcessMessage(PID_BROWSER, reply);
      }
      return true;
    }
    return false;
  }

 private:
  struct WidthFitControl {
    int ticket;
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> action;
  };

  static void SendWidthFit(CefRefPtr<CefFrame> frame, int ticket, int query, int status = 0,
                           int viewport = 0, int content = 0, double scale = 0, bool responsive = false,
                           bool observing = false, int cssWidth = 0) {
    if (!frame->IsValid()) {
      return;
    }
    auto message = CefProcessMessage::Create(kMsgPageWidthFit);
    auto args = message->GetArgumentList();
    args->SetInt(0, ticket);
    args->SetInt(1, query);
    args->SetInt(2, status);
    args->SetInt(3, viewport);
    args->SetInt(4, content);
    args->SetDouble(5, scale);
    args->SetBool(6, responsive);
    args->SetBool(7, observing);
    args->SetInt(8, cssWidth);
    frame->SendProcessMessage(PID_BROWSER, message);
  }

  void StopWidthFit(std::map<std::string, WidthFitControl>::iterator it) {
    const WidthFitControl control = it->second;
    width_fits_.erase(it);
    if (control.context->IsValid() && control.context->Enter()) {
      control.action->ExecuteFunction(nullptr, {CefV8Value::CreateInt(0)});
      control.context->Exit();
    }
  }

  void HandleWidthFit(CefRefPtr<CefFrame> frame, CefRefPtr<CefListValue> args) {
    if (!frame || !frame->IsValid() || !frame->IsMain() || !args || args->GetSize() < 2) {
      return;
    }
    const int ticket = args->GetInt(0);
    const int query = args->GetInt(1);
    const std::string key = frame->GetIdentifier().ToString();
    auto it = width_fits_.find(key);
    if (!query) {
      if (it != width_fits_.end() && it->second.ticket == ticket) {
        StopWidthFit(it);
      }
      return;
    }
    if (args->GetSize() != 8) {
      return;
    }
    CefRefPtr<CefV8Context> context = frame->GetV8Context();
    if (!context || !context->IsValid()) {
      SendWidthFit(frame, ticket, query);
      return;
    }
    if (it != width_fits_.end() && (it->second.ticket != ticket || !it->second.context->IsSame(context))) {
      StopWidthFit(it);
      it = width_fits_.end();
    }
    if (!context->Enter()) {
      SendWidthFit(frame, ticket, query);
      return;
    }
    if (it == width_fits_.end()) {
      CefRefPtr<CefV8Value> factory;
      CefRefPtr<CefV8Exception> exception;
      if (context->Eval(kPageWidthFit, "", 1, factory, exception) && factory && factory->IsFunction()) {
        auto report = CefV8Value::CreateFunction("reportWidth", new PrintHoldNative(
            [this, frame, key, ticket](const CefV8ValueList& values) -> CefRefPtr<CefV8Value> {
              auto live = width_fits_.find(key);
              if (live == width_fits_.end() || live->second.ticket != ticket || values.size() != 8) {
                return nullptr;
              }
              SendWidthFit(frame, ticket, values[0]->GetIntValue(), values[1]->GetIntValue(),
                           values[2]->GetIntValue(), values[3]->GetIntValue(), values[4]->GetDoubleValue(),
                           values[5]->GetBoolValue(), values[6]->GetBoolValue(), values[7]->GetIntValue());
              if (!values[6]->GetBoolValue()) {
                width_fits_.erase(live);  // clean page or pagehide: no observer or pending task
              }
              return nullptr;
            }));
        auto action = factory->ExecuteFunction(nullptr, {report});
        if (action && action->IsFunction()) {
          it = width_fits_.emplace(key, WidthFitControl{ticket, context, action}).first;
        }
      }
    }
    bool started = false;
    if (it != width_fits_.end()) {
      const auto action = it->second.action;
      started = action->ExecuteFunction(nullptr, {
          CefV8Value::CreateInt(query), CefV8Value::CreateDouble(args->GetDouble(2)),
          CefV8Value::CreateDouble(args->GetDouble(3)), CefV8Value::CreateDouble(args->GetDouble(4)),
          CefV8Value::CreateInt(args->GetInt(5)), CefV8Value::CreateBool(args->GetBool(6)),
          CefV8Value::CreateInt(args->GetInt(7))}) != nullptr;
    }
    context->Exit();
    if (!started) {
      SendWidthFit(frame, ticket, query);
    }
  }

  std::shared_ptr<const std::vector<UserScript>> SharedScripts(int version, CefRefPtr<CefListValue> list) {
    if (version >= 0 && version == cached_scripts_version_ && cached_scripts_) {
      return cached_scripts_;
    }
    auto parsed = std::make_shared<const std::vector<UserScript>>(ParseScripts(list));
    if (version >= 0 && version >= cached_scripts_version_) {
      cached_scripts_version_ = version;
      cached_scripts_ = parsed;
    }
    return parsed;
  }

  // Patch 0026: a page whose scripts use the field detector's watch (a script naming its prelude, not skipped).
  static bool UsesFieldWatch(const BrowserData& d) {
    for (const auto& s : *d.scripts) {
      if (s.prelude == kFieldsPrelude && !SkipScript(s.name)) {
        return true;
      }
    }
    return false;
  }

  // The signal is process-wide in the engine: on while a page in this renderer runs or ran the field scripts (Dew
  // Keychain is the password manager), off once all of them are gone, so a renderer with only other pages posts no wakes.
  void UpdateNativeFormSignal() {
    NativeFormSignalFn fn = NativeFormSignalExport();
    if (!fn || native_form_signal_ == kSignalUnknownVersion) {
      return;
    }
    bool wanted = false;
    for (auto& entry : browsers_) {
      entry.second.field_watch = entry.second.field_watch || UsesFieldWatch(entry.second);
      wanted = wanted || entry.second.field_watch;
    }
    const int state = wanted ? 1 : 0;
    if (state == native_form_signal_) {
      return;
    }
    // 0051 (0026 v4): fast coalesced Blink classifier (+ mode 3 skipping Chrome AutofillAgent when Dew owns autofill).
    // Keep mode 2 when Chromium conditional passkeys are enabled or when DEW_ENGINE_FORM_SIGNAL=v2 asks for autofill
    // compatibility mode; report v4 honestly in both cases since 0051 replaces the v2/v3 classifier.
    if (NativeFormSignalV4Export()) {
      const int v4_mode = kFormSignalRequestedMode == 1
                              ? 1
                              : ((kFormSignalRequestedMode == 2 || kChromiumPasskeyFlows.conditional) ? 2 : 3);
      if (NativeFormSignalV4Export()(wanted ? v4_mode : 0) == 4) {
        native_form_signal_ = state;
        form_signal_v2_ = true;
        form_signal_v3_ = (v4_mode == 3);
        form_signal_v4_ = true;
        return;
      }
      NativeFormSignalV4Export()(0);
      form_signal_v4_ = false;
    }
    // 0040 (0026 v3): coalesced narrow signal + skip Chrome's own AutofillAgent extraction when Dew owns autofill.
    // Keep mode 2 when Chromium conditional passkeys are enabled so PasswordAutofillAgent stays active for them.
    if (NativeFormSignalV3Export() && kFormSignalRequestedMode == 3 && !kChromiumPasskeyFlows.conditional) {
      if (NativeFormSignalV3Export()(wanted ? 3 : 0) == 3) {
        native_form_signal_ = state;
        form_signal_v2_ = true;
        form_signal_v3_ = true;
        form_signal_v4_ = false;
        return;
      }
      NativeFormSignalV3Export()(0);
      form_signal_v3_ = false;
    }
    // 0026 v2: its own switch, with the mode this run asks for, where the engine has it. It answers 2; any other answer
    // is a v2 this app doesn't know: that one off, and v1's switch as on an engine without v2.
    if (NativeFormSignalV2Export()) {
      const int v2_mode = kFormSignalRequestedMode == 1 ? 1 : 2;
      if (NativeFormSignalV2Export()(wanted ? v2_mode : 0) == 2) {
        native_form_signal_ = state;
        form_signal_v2_ = true;
        form_signal_v3_ = false;
        return;
      }
      NativeFormSignalV2Export()(0);
      form_signal_v2_ = false;
      form_signal_v3_ = false;
    }
    // Version 1 answers 1. Any other answer is an engine this app doesn't know: off, and the scripts keep observing.
    if (fn(state) != 1) {
      fn(0);
      native_form_signal_ = kSignalUnknownVersion;
      return;
    }
    native_form_signal_ = state;
  }

  bool NativeFormSignalActive(const BrowserData& d) const { return native_form_signal_ == 1 && UsesFieldWatch(d); }

  // "on (flag set)", or why the page's flag isn't set: the export's lookup, the engine's answer, or the switch state.
  std::string NativeFormSignalReport(const BrowserData& d) {
    NativeFormSignalFn fn = NativeFormSignalExport();
    std::string state;
    if (!fn) {
      state = "no export: " + NativeFormSignalLookup();
    } else if (native_form_signal_ == kSignalUnknownVersion) {
      state = "export answered an unknown version";
    } else if (native_form_signal_ == 1) {
      state = std::string(UsesFieldWatch(d) ? "on (flag set)" : "on, page without the field scripts") + "; export " +
              NativeFormSignalLookup();
    } else {
      state = native_form_signal_ == 0 ? "switched off" : "never switched on";
    }
    if (form_signal_v2_) {
      uint64_t n[4] = {0, 0, 0, 0};
      if (NativeFormSignalV2StatsExport()) {
        NativeFormSignalV2StatsExport()(n);
      }
      const char* label = form_signal_v4_
                              ? (kFormSignalRequestedMode == 1
                                     ? "broad (v1's filter)"
                                     : (form_signal_v3_ ? "narrow (v4)" : "narrow (v4, autofill-compat)"))
                              : (form_signal_v3_ ? "narrow (v3)"
                                                 : (kFormSignalRequestedMode == 1 ? "broad (v1's filter)" : "narrow"));
      state += std::string("; signal v2 ") + label + ": calls " + std::to_string(n[0]) + ", candidates " +
               std::to_string(n[1]) + ", wakes " + std::to_string(n[2]) + ", latched " + std::to_string(n[3]);
    }
    return state;
  }

  // CefFrame::GetV8Context() is the frame's main-world context (blink MainWorldScriptContext); CEF exposes no world
  // id, so a context is the main world iff it is that context. During the main world's own creation the context is
  // already registered, so the comparison holds there too.
  static bool IsMainWorld(CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) {
    if (!frame || !context) {
      return false;
    }
    CefRefPtr<CefV8Context> main = frame->GetV8Context();
    return main && main->IsValid() && main->IsSame(context);
  }

  void MainContentLoaded(const std::string& frame_key, CefRefPtr<CefFrame> frame) {
    auto it = content_.find(frame_key);
    if (it == content_.end() || it->second.loaded) {
      return;
    }
    it->second.loaded = true;
    if (it->second.waiting >= 0) {
      SendMainContent(frame, it->second.waiting);
      it->second.waiting = -1;
    }
  }

  static void SendMainContent(CefRefPtr<CefFrame> frame, int generation) {
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgContent);
    msg->GetArgumentList()->SetInt(0, generation);
    msg->GetArgumentList()->SetInt(1, static_cast<int>(getpid()));
    frame->SendProcessMessage(PID_BROWSER, msg);
  }

  static bool IsWeb(const std::string& url) {
    return url.rfind("http://", 0) == 0 || url.rfind("https://", 0) == 0 || url.rfind("file://", 0) == 0;
  }

  // An about:blank or about:srcdoc iframe (nested ones too) of a web page: where editors keep what's typed.
  static bool IsBlankFrameOfWebPage(CefRefPtr<CefFrame> frame) {
    for (CefRefPtr<CefFrame> f = frame; f && !f->IsMain(); f = f->GetParent()) {
      const std::string url = f->GetURL().ToString();
      if (!url.empty() && url.rfind("about:blank", 0) != 0 && url.rfind("about:srcdoc", 0) != 0) {
        return false;
      }
      CefRefPtr<CefFrame> parent = f->GetParent();
      if (parent && IsWeb(parent->GetURL().ToString())) {
        return true;
      }
    }
    return false;
  }

  // Full kPasskeyGate in this main world, once per document. Compiled without a script name, as the print hold:
  // a page's stack through a stand-in shows "<anonymous>" frames, not a Dew address.
  void InstallFullPasskeyGate(CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) {
    if (kChromiumPasskeyFlows.all()) {
      return;
    }
    const std::string key = frame->GetIdentifier().ToString();
    if (HasPasskeyGate(key, context)) {
      return;
    }
    CefRefPtr<CefV8Value> factory;
    CefRefPtr<CefV8Exception> exc;
    if (!context->Eval(kPasskeyGate, "", 1, factory, exc) || !factory || !factory->IsFunction()) {
      return;
    }
    const PasskeyFlows& flows = kChromiumPasskeyFlows;
    CefRefPtr<CefV8Value> config = CefV8Value::CreateObject(nullptr, nullptr);
    config->SetValue("conditional", CefV8Value::CreateBool(flows.conditional), V8_PROPERTY_ATTRIBUTE_NONE);
    config->SetValue("get", CefV8Value::CreateBool(flows.get), V8_PROPERTY_ATTRIBUTE_NONE);
    config->SetValue("create", CefV8Value::CreateBool(flows.create), V8_PROPERTY_ATTRIBUTE_NONE);
    config->SetValue("digital", CefV8Value::CreateBool(flows.digital), V8_PROPERTY_ATTRIBUTE_NONE);
    config->SetValue("immediate", CefV8Value::CreateBool(flows.immediate), V8_PROPERTY_ATTRIBUTE_NONE);
    CefRefPtr<CefV8Value> state = CefV8Value::CreateFunction("state", new PrintHoldNative([this, key](const CefV8ValueList& args) {
      CefRefPtr<CefV8Context> current = CefV8Context::GetCurrentContext();
      if (!current) {
        return CefV8Value::CreateBool(false);
      }
      if (!args.empty() && args[0] && args[0]->IsBool() && args[0]->GetBoolValue()) {
        passkey_gates_[key] = current;
        return CefV8Value::CreateBool(true);
      }
      return CefV8Value::CreateBool(HasPasskeyGate(key, current));
    }));
    factory->ExecuteFunction(nullptr, {config, state});
  }

  // Installs or re-runs `kSpareNotificationMute` in this V8 context, reusing one per-context wrapper closure and
  // `WeakSet` across `OnContextCreated`, `OnLoadStart`, and `DOMContentLoaded` so wrapper identities stay stable.
  void InstallSpareNotificationMute(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) {
    const std::string key = frame->GetIdentifier().ToString();
    auto existing = spare_notif_mutes_.find(key);
    if (existing != spare_notif_mutes_.end() && existing->second.context->IsSame(context)) {
      existing->second.wrap->ExecuteFunction(nullptr, {});
      return;
    }
    CefRefPtr<CefV8Value> factory;
    CefRefPtr<CefV8Exception> exc;
    if (!context->Eval(kSpareNotificationMute, "", 1, factory, exc) || !factory || !factory->IsFunction()) {
      return;
    }
    const int browser_id = browser->GetIdentifier();
    CefRefPtr<PrintHoldNative> check = new PrintHoldNative([this, browser_id](const CefV8ValueList&) -> CefRefPtr<CefV8Value> {
      auto it = browsers_.find(browser_id);
      const bool active = it != browsers_.end() && it->second.speculative_preload == 1;
      return CefV8Value::CreateBool(active);
    });
    CefRefPtr<CefV8Value> wrap = factory->ExecuteFunction(nullptr, {CefV8Value::CreateFunction("isSpeculativePreload", check)});
    if (wrap && wrap->IsFunction()) {
      spare_notif_mutes_[key] = {context, wrap};
    }
  }

  // Installs the lightweight lazy passkey trap (`kPasskeyKeeper`) at commit / context creation, deferring full
  // `kPasskeyGate` compilation and 5 Proxy stand-ins until the page touches WebAuthn APIs.
  void InstallPasskeyGate(CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context, bool allow_deferred) {
    if (kChromiumPasskeyFlows.all()) {
      return;  // everything goes to Chromium
    }
    const std::string key = frame->GetIdentifier().ToString();
    if (HasPasskeyGate(key, context) || HasPasskeyKeeper(key, context)) {
      return;
    }
    CefRefPtr<CefV8Value> global = context->GetGlobal();
    CefRefPtr<CefV8Value> creds = global ? global->GetValue("CredentialsContainer") : nullptr;
    CefRefPtr<CefV8Value> pkc = global ? global->GetValue("PublicKeyCredential") : nullptr;
    const bool ready = creds && creds->IsFunction() && pkc && pkc->IsFunction();
    if (!ready) {
      if (!allow_deferred) {
        return;
      }
      CefRefPtr<CefV8Value> secure = global ? global->GetValue("isSecureContext") : nullptr;
      if (secure && secure->IsBool() && !secure->GetBoolValue()) {
        return;
      }
    }
    static const bool kPasskeyEager = getenv("DEW_PASSKEY_EAGER") != nullptr;
    if (kPasskeyEager) {
      InstallFullPasskeyGate(frame, context);
      return;
    }
    passkey_keepers_[key] = context;
    CefRefPtr<CefV8Value> factory;
    CefRefPtr<CefV8Exception> exc;
    if (!context->Eval(kPasskeyKeeper, "", 1, factory, exc) || !factory || !factory->IsFunction()) {
      passkey_keepers_.erase(key);
      InstallFullPasskeyGate(frame, context);
      return;
    }
    CefRefPtr<CefV8Value> arm_native =
        CefV8Value::CreateFunction("armPasskey", new PrintHoldNative([this, key](const CefV8ValueList&) {
          CefRefPtr<CefV8Context> current = CefV8Context::GetCurrentContext();
          CefRefPtr<CefFrame> current_frame = current ? current->GetFrame() : nullptr;
          if (!current || !current_frame || HasPasskeyGate(key, current)) {
            return CefV8Value::CreateBool(false);
          }
          auto it = passkey_keepers_.find(key);
          if (it != passkey_keepers_.end() && it->second->IsSame(current)) {
            passkey_keepers_.erase(it);
          }
          InstallFullPasskeyGate(current_frame, current);
          return CefV8Value::CreateBool(true);
        }));
    factory->ExecuteFunction(nullptr, {arm_native, CefV8Value::CreateBool(allow_deferred)});
  }

  bool HasPasskeyGate(const std::string& key, CefRefPtr<CefV8Context> context) const {
    auto it = passkey_gates_.find(key);
    return it != passkey_gates_.end() && it->second->IsSame(context);
  }

  bool HasPasskeyKeeper(const std::string& key, CefRefPtr<CefV8Context> context) const {
    auto it = passkey_keepers_.find(key);
    return it != passkey_keepers_.end() && it->second->IsSame(context);
  }

  // "dew.shown" for `frame`: a print held there (its current document's) goes ahead once the page is shown.
  void PageShownChanged(CefRefPtr<CefFrame> frame) {
    auto it = print_holds_.find(frame->GetIdentifier().ToString());
    if (it == print_holds_.end()) {
      return;
    }
    PrintHoldWait wait = it->second;
    if (!wait.context->IsValid() || !wait.context->Enter()) {
      print_holds_.erase(it);
      return;
    }
    wait.release->ExecuteFunction(nullptr, {});
    wait.context->Exit();
  }

  /// What the observer returned (nullptr when it didn't run).
  static CefRefPtr<CefV8Value> RunWithFunction(CefRefPtr<CefV8Context> context, const char* factory, CefRefPtr<CefV8Value> fn,
                                               CefRefPtr<CefV8Value> arg = nullptr) {
    CefRefPtr<CefV8Value> f;
    CefRefPtr<CefV8Exception> exc;
    if (context->Eval(factory, "dew-internal://observer", 1, f, exc) && f && f->IsFunction()) {
      return arg ? f->ExecuteFunction(nullptr, {fn, arg}) : f->ExecuteFunction(nullptr, {fn});
    }
    return nullptr;
  }

  CefRefPtr<CefV8Value> InstallFullMediaObserver(CefRefPtr<CefV8Context> ctx,
                                                 const std::string& key,
                                                 CefRefPtr<CefV8Value> trigger_el,
                                                 CefRefPtr<Bridge> bridge,
                                                 bool from_keeper,
                                                 bool native_media_hook = false,
                                                 bool drm_watch = false) {
    // Guard against re-entrant media wakes (e.g. wrapSession() reading navigator.mediaSession while kMediaObserver is
    // installing, before media_controls_[key] and the page's media hook are populated).
    if (!media_arming_in_progress_.insert(key).second) {
      return CefV8Value::CreateNull();
    }
    struct MediaArmGuard {
      std::set<std::string>& set;
      const std::string& k;
      ~MediaArmGuard() { set.erase(k); }
    } arm_guard{media_arming_in_progress_, key};
    CefRefPtr<CefV8Value> f;
    CefRefPtr<CefV8Exception> exc;
    if (ctx->Eval(kMediaObserver, "dew-internal://observer", 1, f, exc) && f && f->IsFunction()) {
      const bool native_audio_tap = native_media_hook && NativeMediaWakeActive();
      CefRefPtr<CefV8Value> res =
          f->ExecuteFunction(nullptr, {CefV8Value::CreateFunction("media", bridge),
                                       trigger_el ? trigger_el : CefV8Value::CreateNull(),
                                       CefV8Value::CreateBool(from_keeper),
                                       CefV8Value::CreateBool(native_media_hook),
                                       CefV8Value::CreateBool(drm_watch),
                                       CefV8Value::CreateBool(native_audio_tap)});
      if (res && res->IsArray()) {
        CefRefPtr<CefV8Value> control = res->GetValue(0);
        if (control && control->IsFunction()) {
          media_controls_[key] = {ctx, control};
        }
        CefRefPtr<CefV8Value> late = res->GetValue(1);
        if (native_media_hook && NativeBootstrap().capture_media_v2 && late && late->IsFunction()) {
          CefRefPtr<CefV8Value> global = ctx->GetGlobal();
          global->SetValue("__dewMediaHook", late, V8_PROPERTY_ATTRIBUTE_DONTENUM);
          if (res->GetArrayLength() >= 3) {
            CefRefPtr<CefV8Value> audio_tap = res->GetValue(2);
            if (audio_tap && audio_tap->IsFunction()) {
              global->SetValue("__dewAudioTap", audio_tap, V8_PROPERTY_ATTRIBUTE_DONTENUM);
            }
          }
          if (res->GetArrayLength() >= 4) {
            CefRefPtr<CefV8Value> ks_hook = res->GetValue(3);
            if (ks_hook && ks_hook->IsFunction()) {
              global->SetValue("__dewKeySessionHook", ks_hook, V8_PROPERTY_ATTRIBUTE_DONTENUM);
            }
          }
          if (res->GetArrayLength() >= 5) {
            CefRefPtr<CefV8Value> rmksa_hook = res->GetValue(4);
            if (rmksa_hook && rmksa_hook->IsFunction()) {
              global->SetValue("__dewRmksaResult", rmksa_hook, V8_PROPERTY_ATTRIBUTE_DONTENUM);
            }
          }
          (void)NativeBootstrap().capture_media_v2();
        }
        if (late && late->IsFunction()) {
          return late;
        }
      } else if (res && res->IsFunction()) {
        media_controls_[key] = {ctx, res};
      }
    }
    return CefV8Value::CreateNull();
  }

  static void InstallColorObserver(CefRefPtr<CefV8Context> ctx, CefRefPtr<Bridge> bridge, bool immediate) {
    CefRefPtr<CefV8Value> f;
    CefRefPtr<CefV8Exception> exc;
    if (ctx->Eval(kColorObserver, "dew-internal://observer", 1, f, exc) && f && f->IsFunction()) {
      f->ExecuteFunction(nullptr, {CefV8Value::CreateFunction("colors", bridge), CefV8Value::CreateBool(immediate)});
    }
  }

  struct PendingFields {
    CefRefPtr<CefV8Context> context;
    std::shared_ptr<const std::string> prelude_source;
    std::vector<UserScript> scripts;
  };

  void InstallFrameBootstrap(int browser_id,
                             const std::string& key,
                             CefRefPtr<CefV8Context> context,
                             CefRefPtr<Bridge> bridge,
                             int flags,
                             PendingFields held_fields) {
    if (flags & kBootMediaKeeper) {
      pending_media_[key] = context;
      keeper_arms_.erase(key);  // the new document's keeper registers its own
    }
    if (flags & kBootColorDefer) {
      pending_colors_[key] = context;
    }
    if (flags & kBootFieldsKeeper) {
      SetPendingFields(key, std::move(held_fields));
    }
    constexpr int kMainOnlyFlags = kBootContentObserver | kBootColorDefer;
    const int shared_flags = flags & ~kMainOnlyFlags;
    const int main_flags = flags & kMainOnlyFlags;
    auto fallbackShared = [&]() {
      if (shared_flags & kBootMediaKeeper) {
        pending_media_.erase(key);
        keeper_arms_.erase(key);
        InstallFullMediaObserver(context, key, nullptr, bridge, /*from_keeper=*/false);
      }
      if (shared_flags & kBootFieldsKeeper) {
        auto it = pending_fields_.find(key);
        if (it != pending_fields_.end()) {
          PendingFields pf = std::move(it->second);
          ErasePendingFields(key);
          BeginFieldsInstall(key, context);
          const EvalFieldsResult res = EvaluatePendingFields(key, context, pf);
          ClearBootstrapHooks(key, context);
          EndFieldsInstall(key, context, res.any_installed || HasAnyFieldHooks(key, context));
        }
      }
    };
    auto fallbackMain = [&]() {
      if (main_flags & kBootColorDefer) {
        pending_colors_.erase(key);
        InstallColorObserver(context, bridge, /*immediate=*/false);
      }
    };
    CefRefPtr<CefV8Value> call_native = CefV8Value::CreateFunction(
        "dewNative", new PrintHoldNative([this, browser_id, key, bridge](const CefV8ValueList& args) -> CefRefPtr<CefV8Value> {
          const int op = (!args.empty() && args[0] && args[0]->IsInt()) ? args[0]->GetIntValue() : -1;
          CefRefPtr<CefV8Context> current = CefV8Context::GetCurrentContext();
          CefRefPtr<CefFrame> current_frame = current ? current->GetFrame() : nullptr;
          switch (op) {
            case 0:  // edited
              if (current_frame) {
                current_frame->SendProcessMessage(PID_BROWSER, CefProcessMessage::Create(kMsgEdited));
              }
              return CefV8Value::CreateUndefined();
            case 1: {  // dewShown
              auto it = browsers_.find(browser_id);
              const int shown = it != browsers_.end() ? it->second.shown : -1;
              return shown < 0 ? CefV8Value::CreateNull() : CefV8Value::CreateBool(shown == 1);
            }
            case 2: {  // onShown
              if (current && args.size() > 1 && args[1] && args[1]->IsFunction()) {
                print_holds_[key] = PrintHoldWait{current, args[1]};
              } else if (current) {
                auto it = print_holds_.find(key);
                if (it != print_holds_.end() && it->second.context->IsSame(current)) {
                  print_holds_.erase(it);
                }
              }
              return CefV8Value::CreateUndefined();
            }
            case 3: {  // armMedia
              auto it = pending_media_.find(key);
              if (it == pending_media_.end() || !current || !it->second->IsSame(current)) {
                return CefV8Value::CreateNull();
              }
              pending_media_.erase(it);
              keeper_arms_.erase(key);
              CefRefPtr<CefV8Value> trigger_el =
                  (args.size() > 1 && args[1] && !args[1]->IsNull() && !args[1]->IsUndefined()) ? args[1] : nullptr;
              const bool native_hook = args.size() > 2 && args[2] && args[2]->IsBool() && args[2]->GetBoolValue();
              auto bit = browsers_.find(browser_id);
              const bool drm_watch = bit != browsers_.end() && bit->second.drm_watch > 0;
              return InstallFullMediaObserver(current, key, trigger_el, bridge, /*from_keeper=*/true, native_hook, drm_watch);
            }
            case 4:  // contentLoaded
              if (current_frame) {
                MainContentLoaded(key, current_frame);
              }
              return CefV8Value::CreateUndefined();
            case 5: {  // armFields
              auto it = pending_fields_.find(key);
              if (it == pending_fields_.end() || !current || !it->second.context->IsSame(current)) {
                return CefV8Value::CreateBool(false);
              }
              PendingFields pf = std::move(it->second);
              ErasePendingFields(key);
              BeginFieldsInstall(key, current);
              const EvalFieldsResult res = EvaluatePendingFields(key, current, pf);
              if (res.all_ok) {
                ClearBootstrapHooks(key, current);
              } else {
                PendingFields rem;
                rem.context = current;
                rem.prelude_source = res.prelude_ok ? nullptr : pf.prelude_source;
                rem.scripts = res.remaining_scripts;
                SetPendingFields(key, std::move(rem), /*keep_hooks=*/true);
              }
              EndFieldsInstall(key, current, res.any_installed || HasAnyFieldHooks(key, current));
              return CefV8Value::CreateBool(res.all_ok);
            }
            case 6: {  // armColor
              auto it = pending_colors_.find(key);
              if (it == pending_colors_.end() || !current || !it->second->IsSame(current)) {
                return CefV8Value::CreateUndefined();
              }
              pending_colors_.erase(it);
              InstallColorObserver(current, bridge, /*immediate=*/true);
              return CefV8Value::CreateUndefined();
            }
            case 7: {  // captureNativeMediaHook (patch 0045)
              CaptureMediaHookFn fn = CaptureMediaHookExport();
              return CefV8Value::CreateBool(fn && fn() == 1);
            }
            case 8: {  // installMediaHookFallback (engines without patch 0045)
              if (!current || args.size() < 3 || !args[1] || !args[2]) {
                return CefV8Value::CreateNull();
              }
              CefRefPtr<CefV8Value> fb;
              CefRefPtr<CefV8Exception> fb_exc;
              if (current->Eval(kMediaHookFallback, "", 1, fb, fb_exc) && fb && fb->IsFunction()) {
                CefRefPtr<CefV8Value> res = fb->ExecuteFunction(nullptr, {args[1], args[2]});
                if (res && res->IsFunction()) {
                  return res;
                }
              }
              return CefV8Value::CreateNull();
            }
            case 9: {  // keeperArm: the media keeper's arm, for a protected playback watch that comes after it
              auto it = pending_media_.find(key);
              if (it != pending_media_.end() && current && it->second->IsSame(current) && args.size() > 1 && args[1] &&
                  args[1]->IsFunction()) {
                keeper_arms_[key] = {current, args[1]};
              }
              return CefV8Value::CreateUndefined();
            }
            case 10: {  // fieldsBootstrapHooks: native-owned rebind/engineWake/arm handles from kFrameBootstrap
              auto it = pending_fields_.find(key);
              if (it != pending_fields_.end() && current && it->second.context->IsSame(current) && args.size() > 2 &&
                  args[1] && args[1]->IsFunction() && args[2] && args[2]->IsFunction()) {
                FieldsHooks& h = EnsureFieldsHooks(key, current);
                h.bootstrap_rebind = args[1];
                h.bootstrap_wake = args[2];
                if (args.size() > 3 && args[3] && args[3]->IsFunction()) {
                  h.bootstrap_arm = args[3];
                }
              }
              return CefV8Value::CreateUndefined();
            }
            default:
              return CefV8Value::CreateUndefined();
          }
        }));
    if (shared_flags != 0) {
      CefRefPtr<CefV8Value> factory;
      CefRefPtr<CefV8Exception> exc;
      if (!context->Eval(kFrameBootstrap, "", 1, factory, exc) || !factory || !factory->IsFunction() ||
          !factory->ExecuteFunction(nullptr, {CefV8Value::CreateInt(shared_flags), call_native})) {
        fallbackShared();
      }
    }
    if (main_flags != 0) {
      CefRefPtr<CefV8Value> main_factory;
      CefRefPtr<CefV8Exception> main_exc;
      if (!context->Eval(kMainFrameBootstrap, "", 1, main_factory, main_exc) || !main_factory ||
          !main_factory->IsFunction() ||
          !main_factory->ExecuteFunction(nullptr, {CefV8Value::CreateInt(main_flags), call_native})) {
        fallbackMain();
      }
    }
  }

  struct EvalFieldsResult {
    bool any_installed = false;
    bool all_ok = false;
    bool prelude_ok = false;
    std::vector<UserScript> remaining_scripts;
  };

  EvalFieldsResult EvaluatePendingFields(const std::string& fkey,
                                         CefRefPtr<CefV8Context> context,
                                         const PendingFields& pf) {
    EvalFieldsResult result;
    if (pf.prelude_source && !HasFieldScriptHook(fkey, context, kFieldsPrelude)) {
      CefRefPtr<CefV8Value> ret;
      CefRefPtr<CefV8Exception> exc;
      const bool eval_ok =
          context->Eval(*pf.prelude_source, "dew-user-script://" + std::string(kFieldsPrelude), 1, ret, exc) && !exc;
      if (eval_ok) {
        CaptureFieldScriptHooks(fkey, context, kFieldsPrelude, ret);
      }
      if (!eval_ok || !HasFieldScriptHook(fkey, context, kFieldsPrelude)) {
        result.remaining_scripts = pf.scripts;
        return result;
      }
      result.prelude_ok = true;
      result.any_installed = true;
    } else {
      result.prelude_ok = true;
    }
    for (const auto& s : pf.scripts) {
      if (HasFieldScriptHook(fkey, context, s.name)) {
        continue;
      }
      CefRefPtr<CefV8Value> ret;
      CefRefPtr<CefV8Exception> exc;
      const bool eval_ok = EvalFieldScript(context, fkey, s.name, s.source, ret, exc);
      if (eval_ok) {
        CaptureFieldScriptHooks(fkey, context, s.name, ret);
      }
      if (eval_ok && (!IsKnownFieldScript(s.name) || HasFieldScriptHook(fkey, context, s.name))) {
        result.any_installed = true;
      } else {
        result.remaining_scripts.push_back(s);
      }
    }
    result.all_ok = result.prelude_ok && result.remaining_scripts.empty();
    return result;
  }

  void PruneDeadSubframeCaches() {
    auto is_live = [this](const std::string& fid) -> bool {
      for (const auto& entry : live_browsers_) {
        for (const auto& b : entry.second) {
          if (b && b->GetFrameByIdentifier(fid)) {
            return true;
          }
        }
      }
      return false;
    };
    for (auto it = loading_subframes_.begin(); it != loading_subframes_.end();) {
      if (!is_live(*it)) {
        EraseDeferredSubframeWake(*it);
        it = loading_subframes_.erase(it);
      } else {
        ++it;
      }
    }
    for (auto it = fields_hooks_.begin(); it != fields_hooks_.end();) {
      if (!is_live(it->first)) {
        FlushPendingSubmitReplies(it->first);
        uint64_t hi = 0, lo = 0;
        if (ParseFrameTokenHex(it->first, &hi, &lo)) {
          const FrameTokenKey key{hi, lo};
          fields_hooks_tokens_.erase(key);
          pending_nested_resets_.erase(key);
          deferred_form_reset_gen_.erase(key);
        }
        it = fields_hooks_.erase(it);
      } else {
        ++it;
      }
    }
    for (auto it = pending_fields_.begin(); it != pending_fields_.end();) {
      if (!is_live(it->first)) {
        uint64_t hi = 0, lo = 0;
        if (ParseFrameTokenHex(it->first, &hi, &lo)) {
          pending_fields_tokens_.erase(FrameTokenKey{hi, lo});
        }
        it = pending_fields_.erase(it);
      } else {
        ++it;
      }
    }
    for (auto it = no_field_scripts_.begin(); it != no_field_scripts_.end();) {
      if (!is_live(it->first)) {
        uint64_t hi = 0, lo = 0;
        if (ParseFrameTokenHex(it->first, &hi, &lo)) {
          no_field_scripts_tokens_.erase(FrameTokenKey{hi, lo});
        }
        it = no_field_scripts_.erase(it);
      } else {
        ++it;
      }
    }
    subframe_cache_prune_at_ =
        std::max<size_t>(256, std::max(loading_subframes_.size(), no_field_scripts_.size()) * 2);
  }

  void RegisterFrameToken(int browser_id, const std::string& frame_id) {
    uint64_t hi = 0, lo = 0;
    if (!ParseFrameTokenHex(frame_id, &hi, &lo)) {
      return;
    }
    if (token_to_frame_.size() > token_cache_prune_at_) {
      for (auto it = token_to_frame_.begin(); it != token_to_frame_.end();) {
        auto lit = live_browsers_.find(it->second.browser_id);
        bool still_live = false;
        if (lit != live_browsers_.end()) {
          for (const auto& b : lit->second) {
            if (b && b->GetFrameByIdentifier(it->second.frame_id)) {
              still_live = true;
              break;
            }
          }
        }
        if (!still_live) {
          it = token_to_frame_.erase(it);
        } else {
          ++it;
        }
      }
      token_cache_prune_at_ = std::max<size_t>(512, token_to_frame_.size() * 2);
    }
    token_to_frame_[FrameTokenKey{hi, lo}] = FrameEntry{browser_id, frame_id};
  }

  CefRefPtr<CefBrowser> FirstLiveBrowser(int browser_id) const {
    auto lit = live_browsers_.find(browser_id);
    if (lit == live_browsers_.end()) {
      return nullptr;
    }
    for (auto rit = lit->second.rbegin(); rit != lit->second.rend(); ++rit) {
      if (*rit) {
        return *rit;
      }
    }
    return nullptr;
  }

  CefRefPtr<CefFrame> LookupFrame(uint64_t hi, uint64_t lo, int* out_browser_id) {
    auto it = token_to_frame_.find(FrameTokenKey{hi, lo});
    if (it != token_to_frame_.end()) {
      const int bid = it->second.browser_id;
      auto lit = live_browsers_.find(bid);
      if (lit != live_browsers_.end()) {
        for (auto rit = lit->second.rbegin(); rit != lit->second.rend(); ++rit) {
          if (*rit) {
            CefRefPtr<CefFrame> frame = (*rit)->GetFrameByIdentifier(it->second.frame_id);
            if (frame && frame->IsValid()) {
              if (out_browser_id) {
                *out_browser_id = bid;
              }
              return frame;
            }
          }
        }
      }
      token_to_frame_.erase(it);
    }
    // Slow fallback: covers initial about:blank / about:srcdoc iframes touched via contentDocument without firing
    // OnLoadStart or OnContextCreated yet. Cache the discovered token so subsequent lookups are O(1).
    for (const auto& entry : live_browsers_) {
      const int bid = entry.first;
      for (auto rit = entry.second.rbegin(); rit != entry.second.rend(); ++rit) {
        if (!*rit) {
          continue;
        }
        std::vector<CefString> ids;
        (*rit)->GetFrameIdentifiers(ids);
        for (const CefString& cid : ids) {
          const std::string sid = cid.ToString();
          uint64_t fhi = 0, flo = 0;
          if (ParseFrameTokenHex(sid, &fhi, &flo) && fhi == hi && flo == lo) {
            CefRefPtr<CefFrame> frame = (*rit)->GetFrameByIdentifier(sid);
            if (frame && frame->IsValid()) {
              RegisterFrameToken(bid, sid);
              if (out_browser_id) {
                *out_browser_id = bid;
              }
              return frame;
            }
          }
        }
      }
    }
    return nullptr;
  }

  std::string LookupContextSecurityOrigin(const std::string& fkey, CefRefPtr<CefV8Context> ctx) const {
    auto it = context_security_origins_.find(fkey);
    if (it != context_security_origins_.end() && it->second.context && ctx && it->second.context->IsSame(ctx)) {
      return it->second.origin;
    }
    return std::string();
  }

  void RecordFieldStreamDocEl(const std::string& fkey, CefRefPtr<CefV8Context> ctx, bool is_passwords) {
    if (!ctx || !ctx->IsValid()) {
      return;
    }
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsSame(ctx)) {
      return;
    }
    if (is_passwords ? (it->second.stream_doc_el != nullptr) : (it->second.autofill_stream_doc_el != nullptr)) {
      return;
    }
    // Copy handles and stream_gen BEFORE reading document/documentElement or calling ok_fn (any V8 call can reenter
    // page code, detach the subframe, and erase fields_hooks_[fkey]).
    const uint64_t saved_gen = it->second.stream_gen;
    CefRefPtr<CefV8Value> ok_fn = is_passwords ? it->second.passwords_stream_ok : it->second.autofill_stream_ok;
    CefRefPtr<CefV8Value> global = ctx->GetGlobal();
    CefRefPtr<CefV8Value> doc = global ? global->GetValue("document") : nullptr;
    CefRefPtr<CefV8Value> doc_el = (doc && doc->IsObject()) ? doc->GetValue("documentElement") : nullptr;
    if (!doc_el || !doc_el->IsObject()) {
      return;
    }
    if (ok_fn && ok_fn->IsFunction()) {
      CefRefPtr<CefV8Value> intact = ok_fn->ExecuteFunction(nullptr, {});
      if (!intact || !intact->IsBool() || !intact->GetBoolValue()) {
        return;
      }
    }
    it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsSame(ctx) ||
        it->second.stream_gen != saved_gen ||
        (is_passwords ? (it->second.stream_doc_el != nullptr) : (it->second.autofill_stream_doc_el != nullptr))) {
      return;
    }
    if (is_passwords) {
      it->second.stream_doc_el = doc_el;
    } else {
      it->second.autofill_stream_doc_el = doc_el;
    }
  }

  bool PrepareFieldReport(const std::string& msg_name,
                          const std::string& fkey,
                          CefRefPtr<CefV8Context> ctx,
                          bool use_retiring,
                          std::string* out_sec_origin,
                          std::string* out_doc_nonce) {
    if (!ctx || !ctx->IsValid() || !out_sec_origin || !out_doc_nonce) {
      return false;
    }
    const std::string sec_origin = LookupContextSecurityOrigin(fkey, ctx);
    if (sec_origin.empty()) {
      return false;
    }
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsSame(ctx)) {
      return false;
    }
    const bool is_passwords = (msg_name == "dew.passwords");
    const bool script_ready =
        it->second.installing ||
        (is_passwords ? (it->second.passwords_dispatch != nullptr) : (it->second.autofill_dispatch != nullptr));
    if (!script_ready) {
      return false;
    }
    const std::string nonce =
        (use_retiring && !it->second.retiring_doc_nonce.empty())
            ? it->second.retiring_doc_nonce
            : it->second.doc_stream_nonce;
    if (nonce.empty()) {
      return false;
    }
    if (!use_retiring) {
      RecordFieldStreamDocEl(fkey, ctx, is_passwords);
      // Re-verify the context/entry survived RecordFieldStreamDocEl's V8 reads.
      it = fields_hooks_.find(fkey);
      if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsSame(ctx) ||
          it->second.doc_stream_nonce != nonce) {
        return false;
      }
    }
    *out_sec_origin = sec_origin;
    *out_doc_nonce = nonce;
    return true;
  }

  CefRefPtr<CefV8Value> CreateNativeFieldPostFn(const std::string& channel, const std::string& fkey) {
    CefRefPtr<NativeFieldPostFn> handler = new NativeFieldPostFn(
        channel, fkey,
        [this](const std::string& ch,
               const std::string& fk,
               CefRefPtr<CefV8Context> c,
               bool use_retiring,
               std::string* out_sec_origin,
               std::string* out_doc_nonce) -> bool {
          return PrepareFieldReport(ch, fk, c, use_retiring, out_sec_origin, out_doc_nonce);
        });
    return CefV8Value::CreateFunction("dewFieldPost", handler);
  }

  static CefRefPtr<CefV8Value> CreateDeadlineCheckFn(uint64_t deadline_ns) {
    return CefV8Value::CreateFunction("dewDeadline", new DeadlineCheckFn(deadline_ns));
  }

  static constexpr int kFieldMaskPasswords = 1;
  static constexpr int kFieldMaskAutofill = 2;
  struct NativeFieldSetters {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> set_input;
    CefRefPtr<CefV8Value> set_textarea;
    CefRefPtr<CefV8Value> set_select;
    CefRefPtr<CefV8Value> get_doc_active;
    CefRefPtr<CefV8Value> get_shadow_root;
    CefRefPtr<CefV8Value> get_shadow_active;
    CefRefPtr<CefV8Value> get_computed_style;
    CefRefPtr<CefV8Value> css_get_prop;
    // Form ownership, submission destination, submit-control, root query, and click primitives captured pre-page-JS.
    CefRefPtr<CefV8Value> el_tag_name;
    CefRefPtr<CefV8Value> el_has_attr;
    CefRefPtr<CefV8Value> el_get_attr;
    CefRefPtr<CefV8Value> el_closest;
    CefRefPtr<CefV8Value> node_get_root_node;
    CefRefPtr<CefV8Value> node_type;
    CefRefPtr<CefV8Value> doc_query_selector;
    CefRefPtr<CefV8Value> doc_query_selector_all;
    CefRefPtr<CefV8Value> frag_query_selector_all;
    CefRefPtr<CefV8Value> el_query_selector_all;
    CefRefPtr<CefV8Value> node_list_length;
    CefRefPtr<CefV8Value> html_click;
    CefRefPtr<CefV8Value> inp_form;
    CefRefPtr<CefV8Value> btn_form;
    CefRefPtr<CefV8Value> sel_form;
    CefRefPtr<CefV8Value> ta_form;
    CefRefPtr<CefV8Value> inp_type;
    CefRefPtr<CefV8Value> btn_type;
    CefRefPtr<CefV8Value> form_action;
    CefRefPtr<CefV8Value> form_method;
    CefRefPtr<CefV8Value> form_target;
    CefRefPtr<CefV8Value> form_enctype;
    CefRefPtr<CefV8Value> btn_form_action;
    CefRefPtr<CefV8Value> btn_form_method;
    CefRefPtr<CefV8Value> btn_form_target;
    CefRefPtr<CefV8Value> btn_form_enctype;
    CefRefPtr<CefV8Value> inp_form_action;
    CefRefPtr<CefV8Value> inp_form_method;
    CefRefPtr<CefV8Value> inp_form_target;
    CefRefPtr<CefV8Value> inp_form_enctype;
    int mask = 0;
  };

  static bool SettersCoverMask(const NativeFieldSetters& s, int needed_mask) {
    if (needed_mask == 0) {
      return true;
    }
    return (s.mask & needed_mask) == needed_mask;
  }

  int FieldScriptMask(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      const std::string& url,
                      const std::string& sec_origin) const {
    if (!browser || !frame || sec_origin.empty()) {
      return 0;
    }
    const bool is_main = frame->IsMain();
    const std::string match_url = (is_main && IsInitialEmptyURL(url)) ? (sec_origin + "/") : url;
    const ParsedURLParts parsed_url = ParseURLView(match_url);
    const bool is_http_or_https = parsed_url.valid && (parsed_url.scheme == "http" || parsed_url.scheme == "https");
    int mask = 0;
    auto it = browsers_.find(browser->GetIdentifier());
    if (it != browsers_.end() && it->second.scripts) {
      for (const auto& s : *it->second.scripts) {
        if (s.prelude != kFieldsPrelude || SkipScript(s.name)) {
          continue;
        }
        if (!FieldScriptApplies(s, match_url, parsed_url, is_http_or_https, sec_origin, is_main)) {
          continue;
        }
        if (s.name == "dew-passwords") {
          mask |= kFieldMaskPasswords;
        } else if (s.name == "dew-autofill") {
          mask |= kFieldMaskAutofill;
        }
      }
    }
    // Dew Agent can install `dew-passwords` on demand in a main frame (`kMsgInstallFieldScript`) even when another
    // password manager is currently default; subframes never receive `kMsgInstallFieldScript`.
    if (is_main && is_http_or_https && !SkipScript("dew-passwords")) {
      mask |= kFieldMaskPasswords;
    }
    return mask;
  }

  const NativeFieldSetters* FindAncestorFieldSetters(CefRefPtr<CefFrame> frame, int needed_mask) const {
    if (!frame || needed_mask == 0) {
      return nullptr;
    }
    for (CefRefPtr<CefFrame> anc = frame->GetParent(); anc && anc->IsValid(); anc = anc->GetParent()) {
      auto it = native_field_setters_.find(anc->GetIdentifier().ToString());
      if (it == native_field_setters_.end() || !it->second.context || !it->second.context->IsValid()) {
        continue;
      }
      CefRefPtr<CefV8Context> anc_ctx = anc->GetV8Context();
      if (!anc_ctx || !anc_ctx->IsValid() || !it->second.context->IsSame(anc_ctx)) {
        continue;
      }
      if (SettersCoverMask(it->second, needed_mask)) {
        return &it->second;
      }
    }
    return nullptr;
  }

  void CaptureNativeFieldSetters(const std::string& fkey, CefRefPtr<CefV8Context> context, int mask) {
    if (!context || !context->IsValid() || mask == 0 || !context->Enter()) {
      return;
    }
    CefRefPtr<CefV8Value> global = context->GetGlobal();
    CefRefPtr<CefV8Value> obj_ctor = global ? global->GetValue("Object") : nullptr;
    CefRefPtr<CefV8Value> get_desc =
        (obj_ctor && obj_ctor->IsObject()) ? obj_ctor->GetValue("getOwnPropertyDescriptor") : nullptr;
    if (global) {
      auto getAccessor = [&](const char* ctor_name, const char* prop_name, const char* kind) -> CefRefPtr<CefV8Value> {
        if (!obj_ctor || !get_desc || !get_desc->IsFunction()) return nullptr;
        CefRefPtr<CefV8Value> ctor = global->GetValue(ctor_name);
        if (!ctor || !ctor->IsObject()) return nullptr;
        CefRefPtr<CefV8Value> proto = ctor->GetValue("prototype");
        if (!proto || !proto->IsObject()) return nullptr;
        CefRefPtr<CefV8Value> desc = get_desc->ExecuteFunction(obj_ctor, {proto, CefV8Value::CreateString(prop_name)});
        if (get_desc->HasException()) {
          get_desc->ClearException();
          return nullptr;
        }
        if (!desc || !desc->IsObject()) return nullptr;
        CefRefPtr<CefV8Value> fn = desc->GetValue(kind);
        return (fn && fn->IsFunction()) ? fn : nullptr;
      };
      auto getMethod = [&](const char* ctor_name, const char* method_name) -> CefRefPtr<CefV8Value> {
        CefRefPtr<CefV8Value> ctor = global->GetValue(ctor_name);
        if (!ctor || !ctor->IsObject()) return nullptr;
        CefRefPtr<CefV8Value> proto = ctor->GetValue("prototype");
        if (!proto || !proto->IsObject()) return nullptr;
        CefRefPtr<CefV8Value> fn = proto->GetValue(method_name);
        return (fn && fn->IsFunction()) ? fn : nullptr;
      };
      NativeFieldSetters s;
      s.context = context;
      s.set_input = getAccessor("HTMLInputElement", "value", "set");
      s.get_doc_active = getAccessor("Document", "activeElement", "get");
      if (!s.get_doc_active) {
        s.get_doc_active = getAccessor("HTMLDocument", "activeElement", "get");
      }
      s.get_shadow_root = getAccessor("Element", "shadowRoot", "get");
      s.get_shadow_active = getAccessor("ShadowRoot", "activeElement", "get");
      CefRefPtr<CefV8Value> gcs = global->GetValue("getComputedStyle");
      if (gcs && gcs->IsFunction()) {
        s.get_computed_style = gcs;
      }
      s.css_get_prop = getMethod("CSSStyleDeclaration", "getPropertyValue");
      if ((mask & kFieldMaskPasswords) != 0) {
        s.el_tag_name = getAccessor("Element", "tagName", "get");
        s.el_has_attr = getMethod("Element", "hasAttribute");
        s.el_get_attr = getMethod("Element", "getAttribute");
        s.el_closest = getMethod("Element", "closest");
        s.node_get_root_node = getMethod("Node", "getRootNode");
        s.node_type = getAccessor("Node", "nodeType", "get");
        s.doc_query_selector = getMethod("Document", "querySelector");
        s.doc_query_selector_all = getMethod("Document", "querySelectorAll");
        s.frag_query_selector_all = getMethod("DocumentFragment", "querySelectorAll");
        s.el_query_selector_all = getMethod("Element", "querySelectorAll");
        s.node_list_length = getAccessor("NodeList", "length", "get");
        s.html_click = getMethod("HTMLElement", "click");
        s.inp_form = getAccessor("HTMLInputElement", "form", "get");
        s.btn_form = getAccessor("HTMLButtonElement", "form", "get");
        s.sel_form = getAccessor("HTMLSelectElement", "form", "get");
        s.ta_form = getAccessor("HTMLTextAreaElement", "form", "get");
        s.inp_type = getAccessor("HTMLInputElement", "type", "get");
        s.btn_type = getAccessor("HTMLButtonElement", "type", "get");
        s.form_action = getAccessor("HTMLFormElement", "action", "get");
        s.form_method = getAccessor("HTMLFormElement", "method", "get");
        s.form_target = getAccessor("HTMLFormElement", "target", "get");
        s.form_enctype = getAccessor("HTMLFormElement", "enctype", "get");
        s.btn_form_action = getAccessor("HTMLButtonElement", "formAction", "get");
        s.btn_form_method = getAccessor("HTMLButtonElement", "formMethod", "get");
        s.btn_form_target = getAccessor("HTMLButtonElement", "formTarget", "get");
        s.btn_form_enctype = getAccessor("HTMLButtonElement", "formEnctype", "get");
        s.inp_form_action = getAccessor("HTMLInputElement", "formAction", "get");
        s.inp_form_method = getAccessor("HTMLInputElement", "formMethod", "get");
        s.inp_form_target = getAccessor("HTMLInputElement", "formTarget", "get");
        s.inp_form_enctype = getAccessor("HTMLInputElement", "formEnctype", "get");
      }
      if ((mask & kFieldMaskAutofill) != 0) {
        s.set_textarea = getAccessor("HTMLTextAreaElement", "value", "set");
        s.set_select = getAccessor("HTMLSelectElement", "selectedIndex", "set");
      }
      const bool has_dom =
          (s.get_doc_active && s.get_shadow_root && s.get_shadow_active && s.get_computed_style && s.css_get_prop);
      const bool has_form_dom =
          (s.el_tag_name && s.el_has_attr && s.el_get_attr && s.el_closest && s.node_get_root_node && s.node_type &&
           s.doc_query_selector && s.doc_query_selector_all && s.frag_query_selector_all && s.el_query_selector_all &&
           s.node_list_length && s.html_click &&
           s.inp_form && s.btn_form && s.sel_form && s.ta_form && s.inp_type && s.btn_type &&
           s.form_action && s.form_method && s.form_target && s.form_enctype &&
           s.btn_form_action && s.btn_form_method && s.btn_form_target && s.btn_form_enctype &&
           s.inp_form_action && s.inp_form_method && s.inp_form_target && s.inp_form_enctype);
      if ((mask & kFieldMaskPasswords) != 0 && s.set_input && has_dom && has_form_dom) {
        s.mask |= kFieldMaskPasswords;
      }
      if ((mask & kFieldMaskAutofill) != 0 && s.set_input && s.set_textarea && s.set_select && has_dom) {
        s.mask |= kFieldMaskAutofill;
      }
      if (s.mask != 0) {
        native_field_setters_[fkey] = std::move(s);
      }
    }
    context->Exit();
  }

  // Pure C++ Unicode lowercase + NFD + Latin-folding normalizer matching `AutofillPageScript`'s `norm(s)` across all
  // Unicode code points with zero V8 captures or main-world prototype lookups.
  static std::string FoldUTF8ForAutofill(const std::string& utf8) {
    struct FoldEntry {
      uint16_t cp;
      char out[3];
    };
    static constexpr FoldEntry kTable[] = {
      {0x00C0,"a"},{0x00C1,"a"},{0x00C2,"a"},{0x00C3,"a"},{0x00C4,"a"},{0x00C5,"a"},
      {0x00C6,"ae"},{0x00C7,"c"},{0x00C8,"e"},{0x00C9,"e"},{0x00CA,"e"},{0x00CB,"e"},
      {0x00CC,"i"},{0x00CD,"i"},{0x00CE,"i"},{0x00CF,"i"},{0x00D0,"d"},{0x00D1,"n"},
      {0x00D2,"o"},{0x00D3,"o"},{0x00D4,"o"},{0x00D5,"o"},{0x00D6,"o"},{0x00D8,"o"},
      {0x00D9,"u"},{0x00DA,"u"},{0x00DB,"u"},{0x00DC,"u"},{0x00DD,"y"},{0x00DE,"th"},
      {0x00DF,"ss"},{0x00E0,"a"},{0x00E1,"a"},{0x00E2,"a"},{0x00E3,"a"},{0x00E4,"a"},
      {0x00E5,"a"},{0x00E6,"ae"},{0x00E7,"c"},{0x00E8,"e"},{0x00E9,"e"},{0x00EA,"e"},
      {0x00EB,"e"},{0x00EC,"i"},{0x00ED,"i"},{0x00EE,"i"},{0x00EF,"i"},{0x00F0,"d"},
      {0x00F1,"n"},{0x00F2,"o"},{0x00F3,"o"},{0x00F4,"o"},{0x00F5,"o"},{0x00F6,"o"},
      {0x00F8,"o"},{0x00F9,"u"},{0x00FA,"u"},{0x00FB,"u"},{0x00FC,"u"},{0x00FD,"y"},
      {0x00FE,"th"},{0x00FF,"y"},{0x0100,"a"},{0x0101,"a"},{0x0102,"a"},{0x0103,"a"},
      {0x0104,"a"},{0x0105,"a"},{0x0106,"c"},{0x0107,"c"},{0x0108,"c"},{0x0109,"c"},
      {0x010A,"c"},{0x010B,"c"},{0x010C,"c"},{0x010D,"c"},{0x010E,"d"},{0x010F,"d"},
      {0x0110,"d"},{0x0111,"d"},{0x0112,"e"},{0x0113,"e"},{0x0114,"e"},{0x0115,"e"},
      {0x0116,"e"},{0x0117,"e"},{0x0118,"e"},{0x0119,"e"},{0x011A,"e"},{0x011B,"e"},
      {0x011C,"g"},{0x011D,"g"},{0x011E,"g"},{0x011F,"g"},{0x0120,"g"},{0x0121,"g"},
      {0x0122,"g"},{0x0123,"g"},{0x0124,"h"},{0x0125,"h"},{0x0126,"h"},{0x0127,"h"},
      {0x0128,"i"},{0x0129,"i"},{0x012A,"i"},{0x012B,"i"},{0x012C,"i"},{0x012D,"i"},
      {0x012E,"i"},{0x012F,"i"},{0x0130,"i"},{0x0131,"i"},{0x0132,"ij"},{0x0133,"ij"},
      {0x0134,"j"},{0x0135,"j"},{0x0136,"k"},{0x0137,"k"},{0x0139,"l"},{0x013A,"l"},
      {0x013B,"l"},{0x013C,"l"},{0x013D,"l"},{0x013E,"l"},{0x0141,"l"},{0x0142,"l"},
      {0x0143,"n"},{0x0144,"n"},{0x0145,"n"},{0x0146,"n"},{0x0147,"n"},{0x0148,"n"},
      {0x014A,"n"},{0x014B,"n"},{0x014C,"o"},{0x014D,"o"},{0x014E,"o"},{0x014F,"o"},
      {0x0150,"o"},{0x0151,"o"},{0x0152,"oe"},{0x0153,"oe"},{0x0154,"r"},{0x0155,"r"},
      {0x0156,"r"},{0x0157,"r"},{0x0158,"r"},{0x0159,"r"},{0x015A,"s"},{0x015B,"s"},
      {0x015C,"s"},{0x015D,"s"},{0x015E,"s"},{0x015F,"s"},{0x0160,"s"},{0x0161,"s"},
      {0x0162,"t"},{0x0163,"t"},{0x0164,"t"},{0x0165,"t"},{0x0166,"t"},{0x0167,"t"},
      {0x0168,"u"},{0x0169,"u"},{0x016A,"u"},{0x016B,"u"},{0x016C,"u"},{0x016D,"u"},
      {0x016E,"u"},{0x016F,"u"},{0x0170,"u"},{0x0171,"u"},{0x0172,"u"},{0x0173,"u"},
      {0x0174,"w"},{0x0175,"w"},{0x0176,"y"},{0x0177,"y"},{0x0178,"y"},{0x0179,"z"},
      {0x017A,"z"},{0x017B,"z"},{0x017C,"z"},{0x017D,"z"},{0x017E,"z"},{0x017F,"s"},
      {0x01A0,"o"},{0x01A1,"o"},{0x01AF,"u"},{0x01B0,"u"},{0x01CD,"a"},{0x01CE,"a"},
      {0x01CF,"i"},{0x01D0,"i"},{0x01D1,"o"},{0x01D2,"o"},{0x01D3,"u"},{0x01D4,"u"},
      {0x01D5,"u"},{0x01D6,"u"},{0x01D7,"u"},{0x01D8,"u"},{0x01D9,"u"},{0x01DA,"u"},
      {0x01DB,"u"},{0x01DC,"u"},{0x01DE,"a"},{0x01DF,"a"},{0x01E0,"a"},{0x01E1,"a"},
      {0x01E2,"ae"},{0x01E3,"ae"},{0x01E6,"g"},{0x01E7,"g"},{0x01E8,"k"},{0x01E9,"k"},
      {0x01EA,"o"},{0x01EB,"o"},{0x01EC,"o"},{0x01ED,"o"},{0x01F0,"j"},{0x01F4,"g"},
      {0x01F5,"g"},{0x01F8,"n"},{0x01F9,"n"},{0x01FA,"a"},{0x01FB,"a"},{0x01FC,"ae"},
      {0x01FD,"ae"},{0x01FE,"o"},{0x01FF,"o"},{0x0200,"a"},{0x0201,"a"},{0x0202,"a"},
      {0x0203,"a"},{0x0204,"e"},{0x0205,"e"},{0x0206,"e"},{0x0207,"e"},{0x0208,"i"},
      {0x0209,"i"},{0x020A,"i"},{0x020B,"i"},{0x020C,"o"},{0x020D,"o"},{0x020E,"o"},
      {0x020F,"o"},{0x0210,"r"},{0x0211,"r"},{0x0212,"r"},{0x0213,"r"},{0x0214,"u"},
      {0x0215,"u"},{0x0216,"u"},{0x0217,"u"},{0x0218,"s"},{0x0219,"s"},{0x021A,"t"},
      {0x021B,"t"},{0x021E,"h"},{0x021F,"h"},{0x0226,"a"},{0x0227,"a"},{0x0228,"e"},
      {0x0229,"e"},{0x022A,"o"},{0x022B,"o"},{0x022C,"o"},{0x022D,"o"},{0x022E,"o"},
      {0x022F,"o"},{0x0230,"o"},{0x0231,"o"},{0x0232,"y"},{0x0233,"y"},{0x1E00,"a"},
      {0x1E01,"a"},{0x1E02,"b"},{0x1E03,"b"},{0x1E04,"b"},{0x1E05,"b"},{0x1E06,"b"},
      {0x1E07,"b"},{0x1E08,"c"},{0x1E09,"c"},{0x1E0A,"d"},{0x1E0B,"d"},{0x1E0C,"d"},
      {0x1E0D,"d"},{0x1E0E,"d"},{0x1E0F,"d"},{0x1E10,"d"},{0x1E11,"d"},{0x1E12,"d"},
      {0x1E13,"d"},{0x1E14,"e"},{0x1E15,"e"},{0x1E16,"e"},{0x1E17,"e"},{0x1E18,"e"},
      {0x1E19,"e"},{0x1E1A,"e"},{0x1E1B,"e"},{0x1E1C,"e"},{0x1E1D,"e"},{0x1E1E,"f"},
      {0x1E1F,"f"},{0x1E20,"g"},{0x1E21,"g"},{0x1E22,"h"},{0x1E23,"h"},{0x1E24,"h"},
      {0x1E25,"h"},{0x1E26,"h"},{0x1E27,"h"},{0x1E28,"h"},{0x1E29,"h"},{0x1E2A,"h"},
      {0x1E2B,"h"},{0x1E2C,"i"},{0x1E2D,"i"},{0x1E2E,"i"},{0x1E2F,"i"},{0x1E30,"k"},
      {0x1E31,"k"},{0x1E32,"k"},{0x1E33,"k"},{0x1E34,"k"},{0x1E35,"k"},{0x1E36,"l"},
      {0x1E37,"l"},{0x1E38,"l"},{0x1E39,"l"},{0x1E3A,"l"},{0x1E3B,"l"},{0x1E3C,"l"},
      {0x1E3D,"l"},{0x1E3E,"m"},{0x1E3F,"m"},{0x1E40,"m"},{0x1E41,"m"},{0x1E42,"m"},
      {0x1E43,"m"},{0x1E44,"n"},{0x1E45,"n"},{0x1E46,"n"},{0x1E47,"n"},{0x1E48,"n"},
      {0x1E49,"n"},{0x1E4A,"n"},{0x1E4B,"n"},{0x1E4C,"o"},{0x1E4D,"o"},{0x1E4E,"o"},
      {0x1E4F,"o"},{0x1E50,"o"},{0x1E51,"o"},{0x1E52,"o"},{0x1E53,"o"},{0x1E54,"p"},
      {0x1E55,"p"},{0x1E56,"p"},{0x1E57,"p"},{0x1E58,"r"},{0x1E59,"r"},{0x1E5A,"r"},
      {0x1E5B,"r"},{0x1E5C,"r"},{0x1E5D,"r"},{0x1E5E,"r"},{0x1E5F,"r"},{0x1E60,"s"},
      {0x1E61,"s"},{0x1E62,"s"},{0x1E63,"s"},{0x1E64,"s"},{0x1E65,"s"},{0x1E66,"s"},
      {0x1E67,"s"},{0x1E68,"s"},{0x1E69,"s"},{0x1E6A,"t"},{0x1E6B,"t"},{0x1E6C,"t"},
      {0x1E6D,"t"},{0x1E6E,"t"},{0x1E6F,"t"},{0x1E70,"t"},{0x1E71,"t"},{0x1E72,"u"},
      {0x1E73,"u"},{0x1E74,"u"},{0x1E75,"u"},{0x1E76,"u"},{0x1E77,"u"},{0x1E78,"u"},
      {0x1E79,"u"},{0x1E7A,"u"},{0x1E7B,"u"},{0x1E7C,"v"},{0x1E7D,"v"},{0x1E7E,"v"},
      {0x1E7F,"v"},{0x1E80,"w"},{0x1E81,"w"},{0x1E82,"w"},{0x1E83,"w"},{0x1E84,"w"},
      {0x1E85,"w"},{0x1E86,"w"},{0x1E87,"w"},{0x1E88,"w"},{0x1E89,"w"},{0x1E8A,"x"},
      {0x1E8B,"x"},{0x1E8C,"x"},{0x1E8D,"x"},{0x1E8E,"y"},{0x1E8F,"y"},{0x1E90,"z"},
      {0x1E91,"z"},{0x1E92,"z"},{0x1E93,"z"},{0x1E94,"z"},{0x1E95,"z"},{0x1E96,"h"},
      {0x1E97,"t"},{0x1E98,"w"},{0x1E99,"y"},{0x1E9B,"s"},{0x1E9E,"ss"},{0x1EA0,"a"},
      {0x1EA1,"a"},{0x1EA2,"a"},{0x1EA3,"a"},{0x1EA4,"a"},{0x1EA5,"a"},{0x1EA6,"a"},
      {0x1EA7,"a"},{0x1EA8,"a"},{0x1EA9,"a"},{0x1EAA,"a"},{0x1EAB,"a"},{0x1EAC,"a"},
      {0x1EAD,"a"},{0x1EAE,"a"},{0x1EAF,"a"},{0x1EB0,"a"},{0x1EB1,"a"},{0x1EB2,"a"},
      {0x1EB3,"a"},{0x1EB4,"a"},{0x1EB5,"a"},{0x1EB6,"a"},{0x1EB7,"a"},{0x1EB8,"e"},
      {0x1EB9,"e"},{0x1EBA,"e"},{0x1EBB,"e"},{0x1EBC,"e"},{0x1EBD,"e"},{0x1EBE,"e"},
      {0x1EBF,"e"},{0x1EC0,"e"},{0x1EC1,"e"},{0x1EC2,"e"},{0x1EC3,"e"},{0x1EC4,"e"},
      {0x1EC5,"e"},{0x1EC6,"e"},{0x1EC7,"e"},{0x1EC8,"i"},{0x1EC9,"i"},{0x1ECA,"i"},
      {0x1ECB,"i"},{0x1ECC,"o"},{0x1ECD,"o"},{0x1ECE,"o"},{0x1ECF,"o"},{0x1ED0,"o"},
      {0x1ED1,"o"},{0x1ED2,"o"},{0x1ED3,"o"},{0x1ED4,"o"},{0x1ED5,"o"},{0x1ED6,"o"},
      {0x1ED7,"o"},{0x1ED8,"o"},{0x1ED9,"o"},{0x1EDA,"o"},{0x1EDB,"o"},{0x1EDC,"o"},
      {0x1EDD,"o"},{0x1EDE,"o"},{0x1EDF,"o"},{0x1EE0,"o"},{0x1EE1,"o"},{0x1EE2,"o"},
      {0x1EE3,"o"},{0x1EE4,"u"},{0x1EE5,"u"},{0x1EE6,"u"},{0x1EE7,"u"},{0x1EE8,"u"},
      {0x1EE9,"u"},{0x1EEA,"u"},{0x1EEB,"u"},{0x1EEC,"u"},{0x1EED,"u"},{0x1EEE,"u"},
      {0x1EEF,"u"},{0x1EF0,"u"},{0x1EF1,"u"},{0x1EF2,"y"},{0x1EF3,"y"},{0x1EF4,"y"},
      {0x1EF5,"y"},{0x1EF6,"y"},{0x1EF7,"y"},{0x1EF8,"y"},{0x1EF9,"y"},{0x212A,"k"},
      {0x212B,"a"},
    };
    std::string out;
    out.reserve(utf8.size());
    const size_t n = utf8.size();
    for (size_t i = 0; i < n;) {
      const unsigned char b0 = static_cast<unsigned char>(utf8[i]);
      if (b0 < 0x80) {
        if ((b0 >= 'a' && b0 <= 'z') || (b0 >= '0' && b0 <= '9')) {
          out.push_back(static_cast<char>(b0));
        } else if (b0 >= 'A' && b0 <= 'Z') {
          out.push_back(static_cast<char>(b0 + 32));
        }
        ++i;
        continue;
      }
      uint32_t cp = 0;
      if ((b0 & 0xE0) == 0xC0 && i + 1 < n) {
        const unsigned char b1 = static_cast<unsigned char>(utf8[i + 1]);
        if ((b1 & 0xC0) == 0x80) {
          cp = (static_cast<uint32_t>(b0 & 0x1F) << 6) | static_cast<uint32_t>(b1 & 0x3F);
          if (cp < 0x80) cp = 0;
          i += 2;
        } else {
          ++i;
          continue;
        }
      } else if ((b0 & 0xF0) == 0xE0 && i + 2 < n) {
        const unsigned char b1 = static_cast<unsigned char>(utf8[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(utf8[i + 2]);
        if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80) {
          cp = (static_cast<uint32_t>(b0 & 0x0F) << 12) | (static_cast<uint32_t>(b1 & 0x3F) << 6) |
               static_cast<uint32_t>(b2 & 0x3F);
          if (cp < 0x800) cp = 0;
          i += 3;
        } else {
          ++i;
          continue;
        }
      } else if ((b0 & 0xF8) == 0xF0 && i + 3 < n) {
        const unsigned char b1 = static_cast<unsigned char>(utf8[i + 1]);
        const unsigned char b2 = static_cast<unsigned char>(utf8[i + 2]);
        const unsigned char b3 = static_cast<unsigned char>(utf8[i + 3]);
        if ((b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80) {
          i += 4;
        } else {
          ++i;
        }
        continue;
      } else {
        ++i;
        continue;
      }
      if (cp <= 0x212B) {
        const uint16_t key = static_cast<uint16_t>(cp);
        const FoldEntry* begin = kTable;
        const FoldEntry* end = kTable + (sizeof(kTable) / sizeof(kTable[0]));
        const FoldEntry* it = std::lower_bound(
            begin, end, key, [](const FoldEntry& e, uint16_t k) { return e.cp < k; });
        if (it != end && it->cp == key) {
          out.append(it->out);
        }
      }
    }
    return out;
  }

  static CefRefPtr<CefV8Value> CreateNativeNormFn() {
    CefRefPtr<PrintHoldNative> handler = new PrintHoldNative(
        [](const CefV8ValueList& args) -> CefRefPtr<CefV8Value> {
          if (args.empty() || !args[0] || !args[0]->IsString()) {
            return CefV8Value::CreateString("");
          }
          return CefV8Value::CreateString(FoldUTF8ForAutofill(args[0]->GetStringValue().ToString()));
        });
    return CefV8Value::CreateFunction("dewNativeNorm", handler);
  }

  CefRefPtr<CefV8Value> CreateNativeFieldSetFn(const std::string& fkey) {
    CefRefPtr<PrintHoldNative> handler = new PrintHoldNative(
        [this, fkey](const CefV8ValueList& args) -> CefRefPtr<CefV8Value> {
          if (args.size() < 3 || !args[0] || !args[0]->IsObject() || !args[1] || !args[1]->IsInt() || !args[2]) {
            return CefV8Value::CreateBool(false);
          }
          CefRefPtr<CefV8Context> cur = CefV8Context::GetCurrentContext();
          if (!cur || !cur->IsValid()) {
            return CefV8Value::CreateBool(false);
          }
          CefRefPtr<CefFrame> cur_frame = cur->GetFrame();
          if (!cur_frame || !cur_frame->IsValid() || cur_frame->GetIdentifier().ToString() != fkey) {
            return CefV8Value::CreateBool(false);
          }
          const int kind = args[1]->GetIntValue();
          if (kind < 0 || kind > 2 || (kind == 2 ? !args[2]->IsInt() : !args[2]->IsString())) {
            return CefV8Value::CreateBool(false);
          }
          const int needed_mask = (kind == 0) ? (kFieldMaskPasswords | kFieldMaskAutofill) : kFieldMaskAutofill;
          const NativeFieldSetters* setters = nullptr;
          auto it = native_field_setters_.find(fkey);
          if (it != native_field_setters_.end() && it->second.context && it->second.context->IsSame(cur) &&
              (kind == 0 ? (it->second.mask != 0) : SettersCoverMask(it->second, needed_mask))) {
            setters = &it->second;
          } else {
            setters = FindAncestorFieldSetters(cur_frame, kind == 0 ? kFieldMaskPasswords : kFieldMaskAutofill);
            if (!setters && kind == 0) {
              setters = FindAncestorFieldSetters(cur_frame, kFieldMaskAutofill);
            }
          }
          if (!setters) {
            return CefV8Value::CreateBool(false);
          }
          CefRefPtr<CefV8Value> setter = nullptr;
          if (kind == 0) {
            setter = setters->set_input;
          } else if (kind == 1) {
            setter = setters->set_textarea;
          } else if (kind == 2) {
            setter = setters->set_select;
          }
          if (!setter || !setter->IsFunction()) {
            return CefV8Value::CreateBool(false);
          }
          CefRefPtr<CefV8Value> result = setter->ExecuteFunction(args[0], {args[2]});
          if (!result || setter->HasException()) {
            if (setter->HasException()) {
              setter->ClearException();
            }
            return CefV8Value::CreateBool(false);
          }
          return CefV8Value::CreateBool(true);
        });
    return CefV8Value::CreateFunction("dewNativeSet", handler);
  }

  CefRefPtr<CefV8Value> CreateNativeFieldFocusFn(const std::string& fkey) {
    CefRefPtr<PrintHoldNative> handler = new PrintHoldNative(
        [this, fkey](const CefV8ValueList& args) -> CefRefPtr<CefV8Value> {
          CefRefPtr<CefV8Context> cur = CefV8Context::GetCurrentContext();
          if (!cur || !cur->IsValid()) {
            return CefV8Value::CreateNull();
          }
          CefRefPtr<CefFrame> cur_frame = cur->GetFrame();
          if (!cur_frame || !cur_frame->IsValid() || cur_frame->GetIdentifier().ToString() != fkey) {
            return CefV8Value::CreateNull();
          }
          const NativeFieldSetters* setters = nullptr;
          auto it = native_field_setters_.find(fkey);
          if (it != native_field_setters_.end() && it->second.context && it->second.context->IsSame(cur) &&
              it->second.mask != 0) {
            setters = &it->second;
          } else {
            setters = FindAncestorFieldSetters(cur_frame, kFieldMaskPasswords);
            if (!setters) {
              setters = FindAncestorFieldSetters(cur_frame, kFieldMaskAutofill);
            }
          }
          if (!setters || !setters->get_doc_active || !setters->get_shadow_root || !setters->get_shadow_active) {
            return CefV8Value::CreateNull();
          }
          // Retain cached V8 function handles by value across ExecuteFunction calls so OnContextReleased cannot UAF.
          const NativeFieldSetters local = *setters;
          CefRefPtr<CefV8Value> el;
          if (args.empty() || !args[0] || args[0]->IsUndefined() || args[0]->IsNull()) {
            CefRefPtr<CefV8Value> global = cur->GetGlobal();
            CefRefPtr<CefV8Value> doc = global ? global->GetValue("document") : nullptr;
            if (!doc || !doc->IsObject()) {
              return CefV8Value::CreateNull();
            }
            el = local.get_doc_active->ExecuteFunction(doc, {});
            if (local.get_doc_active->HasException()) {
              local.get_doc_active->ClearException();
              return CefV8Value::CreateNull();
            }
          } else {
            if (!args[0]->IsObject()) {
              return CefV8Value::CreateNull();
            }
            el = args[0];
          }
          for (int hops = 0; hops < 64 && el && el->IsObject(); ++hops) {
            CefRefPtr<CefV8Value> sr = local.get_shadow_root->ExecuteFunction(el, {});
            if (local.get_shadow_root->HasException()) {
              local.get_shadow_root->ClearException();
              break;
            }
            if (!sr || !sr->IsObject()) {
              break;
            }
            CefRefPtr<CefV8Value> next = local.get_shadow_active->ExecuteFunction(sr, {});
            if (local.get_shadow_active->HasException()) {
              local.get_shadow_active->ClearException();
              break;
            }
            if (!next || !next->IsObject() || next->IsSame(el)) {
              break;
            }
            el = next;
          }
          return (el && el->IsObject()) ? el : CefV8Value::CreateNull();
        });
    return CefV8Value::CreateFunction("dewNativeFocus", handler);
  }

  CefRefPtr<CefV8Value> CreateNativeFieldVisibilityFn(const std::string& fkey) {
    CefRefPtr<PrintHoldNative> handler = new PrintHoldNative(
        [this, fkey](const CefV8ValueList& args) -> CefRefPtr<CefV8Value> {
          if (args.empty() || !args[0] || !args[0]->IsObject()) {
            return CefV8Value::CreateString("");
          }
          CefRefPtr<CefV8Context> cur = CefV8Context::GetCurrentContext();
          if (!cur || !cur->IsValid()) {
            return CefV8Value::CreateString("");
          }
          CefRefPtr<CefFrame> cur_frame = cur->GetFrame();
          if (!cur_frame || !cur_frame->IsValid() || cur_frame->GetIdentifier().ToString() != fkey) {
            return CefV8Value::CreateString("");
          }
          const NativeFieldSetters* setters = nullptr;
          auto it = native_field_setters_.find(fkey);
          if (it != native_field_setters_.end() && it->second.context && it->second.context->IsSame(cur) &&
              it->second.mask != 0) {
            setters = &it->second;
          } else {
            setters = FindAncestorFieldSetters(cur_frame, kFieldMaskPasswords);
            if (!setters) {
              setters = FindAncestorFieldSetters(cur_frame, kFieldMaskAutofill);
            }
          }
          if (!setters || !setters->get_computed_style || !setters->css_get_prop) {
            return CefV8Value::CreateString("");
          }
          const NativeFieldSetters local = *setters;
          CefRefPtr<CefV8Value> cs = local.get_computed_style->ExecuteFunction(cur->GetGlobal(), {args[0]});
          if (local.get_computed_style->HasException()) {
            local.get_computed_style->ClearException();
            return CefV8Value::CreateString("");
          }
          if (!cs || !cs->IsObject()) {
            return CefV8Value::CreateString("");
          }
          CefRefPtr<CefV8Value> vis = local.css_get_prop->ExecuteFunction(cs, {CefV8Value::CreateString("visibility")});
          if (local.css_get_prop->HasException()) {
            local.css_get_prop->ClearException();
            return CefV8Value::CreateString("");
          }
          return (vis && vis->IsString()) ? vis : CefV8Value::CreateString("");
        });
    return CefV8Value::CreateFunction("dewNativeVisibility", handler);
  }

  CefRefPtr<CefV8Value> CreateNativeFieldFormFn(const std::string& fkey) {
    CefRefPtr<PrintHoldNative> handler = new PrintHoldNative(
        [this, fkey](const CefV8ValueList& args) -> CefRefPtr<CefV8Value> {
          if (args.size() < 2 || !args[0] || !args[0]->IsInt() || !args[1] || !args[1]->IsObject()) {
            return CefV8Value::CreateNull();
          }
          const int op = args[0]->GetIntValue();
          auto failVal = [op]() -> CefRefPtr<CefV8Value> {
            if (op == 2 || op == 3 || op == 6 || op == 7) return CefV8Value::CreateBool(false);
            if (op == 5) return CefV8Value::CreateInt(-1);
            return CefV8Value::CreateNull();
          };
          CefRefPtr<CefV8Context> cur = CefV8Context::GetCurrentContext();
          if (!cur || !cur->IsValid()) {
            return failVal();
          }
          CefRefPtr<CefFrame> cur_frame = cur->GetFrame();
          if (!cur_frame || !cur_frame->IsValid() || cur_frame->GetIdentifier().ToString() != fkey) {
            return failVal();
          }
          const NativeFieldSetters* setters = nullptr;
          auto it = native_field_setters_.find(fkey);
          if (it != native_field_setters_.end() && it->second.context && it->second.context->IsSame(cur) &&
              SettersCoverMask(it->second, kFieldMaskPasswords)) {
            setters = &it->second;
          } else {
            setters = FindAncestorFieldSetters(cur_frame, kFieldMaskPasswords);
          }
          if (!setters) {
            return failVal();
          }
          if (op == 6) {
            // isReady(): native form getters were captured pre-page-JS for this frame or an ancestor.
            return CefV8Value::CreateBool(true);
          }
          // Copy cached handles by value before any ExecuteFunction call so synchronous frame detach /
          // OnContextReleased erasing native_field_setters_[fkey] cannot invalidate the pointer.
          const NativeFieldSetters local = *setters;
          auto asciiLower = [](std::string s) -> std::string {
            for (char& ch : s) {
              if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch + ('a' - 'A'));
            }
            return s;
          };
          auto trimAscii = [](const std::string& s) -> std::string {
            size_t b = 0, e = s.size();
            while (b < e && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n' || s[b] == '\f')) ++b;
            while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n' || s[e - 1] == '\f')) --e;
            return s.substr(b, e - b);
          };
          auto callStr = [&](CefRefPtr<CefV8Value> fn, CefRefPtr<CefV8Value> recv, const CefV8ValueList& fn_args, bool* ok) -> std::string {
            *ok = false;
            if (!fn || !recv || !recv->IsObject()) return std::string();
            CefRefPtr<CefV8Value> r = fn->ExecuteFunction(recv, fn_args);
            if (fn->HasException()) {
              fn->ClearException();
              return std::string();
            }
            if (!r) return std::string();
            if (r->IsNull() || r->IsUndefined()) {
              *ok = true;
              return std::string();
            }
            if (!r->IsString()) return std::string();
            *ok = true;
            return r->GetStringValue().ToString();
          };
          auto callBool = [&](CefRefPtr<CefV8Value> fn, CefRefPtr<CefV8Value> recv, const CefV8ValueList& fn_args, bool* ok) -> bool {
            *ok = false;
            if (!fn || !recv || !recv->IsObject()) return false;
            CefRefPtr<CefV8Value> r = fn->ExecuteFunction(recv, fn_args);
            if (fn->HasException()) {
              fn->ClearException();
              return false;
            }
            if (!r || !r->IsBool()) return false;
            *ok = true;
            return r->GetBoolValue();
          };
          if (op == 0) {
            // formOf(el)
            bool tag_ok = false;
            const std::string tag = callStr(local.el_tag_name, args[1], {}, &tag_ok);
            if (!tag_ok) return CefV8Value::CreateNull();
            CefRefPtr<CefV8Value> fg = nullptr;
            if (tag == "INPUT") fg = local.inp_form;
            else if (tag == "BUTTON") fg = local.btn_form;
            else if (tag == "SELECT") fg = local.sel_form;
            else if (tag == "TEXTAREA") fg = local.ta_form;
            if (fg) {
              CefRefPtr<CefV8Value> f = fg->ExecuteFunction(args[1], {});
              if (fg->HasException()) {
                fg->ClearException();
                return CefV8Value::CreateNull();
              }
              return (f && f->IsObject()) ? f : CefV8Value::CreateNull();
            }
            CefRefPtr<CefV8Value> c = local.el_closest->ExecuteFunction(args[1], {CefV8Value::CreateString("form")});
            if (local.el_closest->HasException()) {
              local.el_closest->ClearException();
              return CefV8Value::CreateNull();
            }
            return (c && c->IsObject()) ? c : CefV8Value::CreateNull();
          }
          if (op == 1) {
            // submitDestination(form, button)
            bool ftag_ok = false;
            if (callStr(local.el_tag_name, args[1], {}, &ftag_ok) != "FORM" || !ftag_ok) {
              return CefV8Value::CreateNull();
            }
            CefRefPtr<CefV8Value> btn = (args.size() >= 3 && args[2] && args[2]->IsObject()) ? args[2] : nullptr;
            std::string btag;
            if (btn) {
              bool btag_ok = false;
              btag = callStr(local.el_tag_name, btn, {}, &btag_ok);
              if (!btag_ok || (btag != "BUTTON" && btag != "INPUT")) {
                return CefV8Value::CreateNull();
              }
            }
            auto readField = [&](const char* attr_name,
                                 CefRefPtr<CefV8Value> form_getter,
                                 CefRefPtr<CefV8Value> btn_getter,
                                 CefRefPtr<CefV8Value> inp_getter,
                                 bool* ok) -> std::string {
              if (btn) {
                bool has_ok = false;
                const bool has = callBool(local.el_has_attr, btn, {CefV8Value::CreateString(attr_name)}, &has_ok);
                if (!has_ok) {
                  *ok = false;
                  return std::string();
                }
                if (has) {
                  return callStr(btag == "BUTTON" ? btn_getter : inp_getter, btn, {}, ok);
                }
              }
              return callStr(form_getter, args[1], {}, ok);
            };
            bool ok1 = false, ok2 = false, ok3 = false, ok4 = false;
            const std::string act = readField("formaction", local.form_action, local.btn_form_action, local.inp_form_action, &ok1);
            const std::string met = readField("formmethod", local.form_method, local.btn_form_method, local.inp_form_method, &ok2);
            std::string tgt = readField("formtarget", local.form_target, local.btn_form_target, local.inp_form_target, &ok3);
            const std::string enc = readField("formenctype", local.form_enctype, local.btn_form_enctype, local.inp_form_enctype, &ok4);
            if (!ok1 || !ok2 || !ok3 || !ok4) {
              return CefV8Value::CreateNull();
            }
            if (tgt.empty()) {
              CefRefPtr<CefV8Value> global = cur->GetGlobal();
              CefRefPtr<CefV8Value> doc = global ? global->GetValue("document") : nullptr;
              if (!doc || !doc->IsObject()) {
                return CefV8Value::CreateNull();
              }
              CefRefPtr<CefV8Value> base_el =
                  local.doc_query_selector->ExecuteFunction(doc, {CefV8Value::CreateString("base[target]")});
              if (local.doc_query_selector->HasException()) {
                local.doc_query_selector->ClearException();
                return CefV8Value::CreateNull();
              }
              if (base_el && base_el->IsObject()) {
                bool base_ok = false;
                tgt = callStr(local.el_get_attr, base_el, {CefV8Value::CreateString("target")}, &base_ok);
                if (!base_ok) {
                  return CefV8Value::CreateNull();
                }
              }
            }
            std::string out;
            out.reserve(act.size() + met.size() + tgt.size() + enc.size() + 3);
            out.append(act);
            out.push_back('\x01');
            out.append(asciiLower(met));
            out.push_back('\x01');
            out.append(tgt);
            out.push_back('\x01');
            out.append(asciiLower(enc));
            return CefV8Value::CreateString(out);
          }
          if (op == 2) {
            // nativeClick(button)
            bool tag_ok = false;
            const std::string tag = callStr(local.el_tag_name, args[1], {}, &tag_ok);
            if (!tag_ok || (tag != "BUTTON" && tag != "INPUT")) {
              return CefV8Value::CreateBool(false);
            }
            CefRefPtr<CefV8Value> click_fn = local.html_click;
            CefRefPtr<CefV8Value> r = click_fn->ExecuteFunction(args[1], {});
            if (click_fn->HasException()) {
              click_fn->ClearException();
              return CefV8Value::CreateBool(false);
            }
            return CefV8Value::CreateBool(r != nullptr);
          }
          if (op == 3) {
            // isSubmitControl(el)
            bool tag_ok = false;
            const std::string tag = callStr(local.el_tag_name, args[1], {}, &tag_ok);
            if (!tag_ok || (tag != "BUTTON" && tag != "INPUT")) {
              return CefV8Value::CreateBool(false);
            }
            bool prop_ok = false;
            const std::string live_prop =
                asciiLower(trimAscii(callStr(tag == "BUTTON" ? local.btn_type : local.inp_type, args[1], {}, &prop_ok)));
            if (!prop_ok) {
              return CefV8Value::CreateBool(false);
            }
            if (tag == "BUTTON") {
              return CefV8Value::CreateBool(live_prop == "submit");
            }
            return CefV8Value::CreateBool(live_prop == "submit" || live_prop == "image");
          }
          if (op == 4) {
            // queryControlsInRoot(form, selector) -> NodeList in exact DOM tree order using pre-page-JS getters.
            if (args.size() < 3 || !args[2] || !args[2]->IsString()) {
              return CefV8Value::CreateNull();
            }
            CefRefPtr<CefV8Value> root = local.node_get_root_node->ExecuteFunction(args[1], {});
            if (local.node_get_root_node->HasException()) {
              local.node_get_root_node->ClearException();
              return CefV8Value::CreateNull();
            }
            if (!root || !root->IsObject()) {
              return CefV8Value::CreateNull();
            }
            CefRefPtr<CefV8Value> nt = local.node_type->ExecuteFunction(root, {});
            if (local.node_type->HasException()) {
              local.node_type->ClearException();
              return CefV8Value::CreateNull();
            }
            if (!nt || !nt->IsInt()) {
              return CefV8Value::CreateNull();
            }
            const int node_type = nt->GetIntValue();
            CefRefPtr<CefV8Value> qsa = nullptr;
            if (node_type == 9) qsa = local.doc_query_selector_all;
            else if (node_type == 11) qsa = local.frag_query_selector_all;
            else if (node_type == 1) qsa = local.el_query_selector_all;
            if (!qsa) {
              return CefV8Value::CreateNull();
            }
            CefRefPtr<CefV8Value> list = qsa->ExecuteFunction(root, {args[2]});
            if (qsa->HasException()) {
              qsa->ClearException();
              return CefV8Value::CreateNull();
            }
            return (list && list->IsObject()) ? list : CefV8Value::CreateNull();
          }
          if (op == 5) {
            // nodeListLength(list) -> native NodeList.prototype.length integer (-1 on failure).
            CefRefPtr<CefV8Value> len = local.node_list_length->ExecuteFunction(args[1], {});
            if (local.node_list_length->HasException()) {
              local.node_list_length->ClearException();
              return CefV8Value::CreateInt(-1);
            }
            if (len && len->IsInt()) return len;
            if (len && len->IsUInt()) return CefV8Value::CreateInt(static_cast<int>(len->GetUIntValue()));
            return CefV8Value::CreateInt(-1);
          }
          if (op == 7) {
            // isImageInput(el) -> true iff el is an <input type="image"> per pre-page-JS getters.
            bool tag_ok = false;
            const std::string tag = callStr(local.el_tag_name, args[1], {}, &tag_ok);
            if (!tag_ok || tag != "INPUT") {
              return CefV8Value::CreateBool(false);
            }
            bool prop_ok = false;
            const std::string live_prop = asciiLower(trimAscii(callStr(local.inp_type, args[1], {}, &prop_ok)));
            return CefV8Value::CreateBool(prop_ok && live_prop == "image");
          }
          return CefV8Value::CreateNull();
        });
    return CefV8Value::CreateFunction("dewNativeForm", handler);
  }

  // Evaluates dew-passwords / dew-autofill inside a lexical closure passing private C++ (__dewNativeRand,
  // __dewNativePost, __dewNativeNorm, __dewNativeSet, __dewNativeFocus, __dewNativeVisibility, __dewNativeForm)
  // before line 1 executes, without exposing any on window.
  bool EvalFieldScript(CefRefPtr<CefV8Context> ctx,
                       const std::string& fkey,
                       const std::string& script_name,
                       const std::string& source,
                       CefRefPtr<CefV8Value>& ret,
                       CefRefPtr<CefV8Exception>& exc) {
    const std::string url = "dew-user-script://" + script_name;
    if (script_name != "dew-passwords" && script_name != "dew-autofill") {
      return ctx->Eval(source, url, 1, ret, exc) && !exc;
    }
    size_t start = 0;
    while (start < source.size() &&
           (source[start] == ' ' || source[start] == '\t' || source[start] == '\r' || source[start] == '\n')) {
      ++start;
    }
    size_t end = source.size();
    while (end > start &&
           (source[end - 1] == ' ' || source[end - 1] == '\t' || source[end - 1] == '\r' ||
            source[end - 1] == '\n' || source[end - 1] == ';')) {
      --end;
    }
    if (end <= start) {
      return false;
    }
    std::string wrapped;
    wrapped.reserve((end - start) + 180);
    wrapped.append("(function(__dewNativeRand,__dewNativePost,__dewNativeNorm,__dewNativeSet,__dewNativeFocus,__dewNativeVisibility,__dewNativeForm){return (");
    wrapped.append(source, start, end - start);
    wrapped.append(");})");
    CefRefPtr<CefV8Value> factory;
    if (!ctx->Eval(wrapped, url, 1, factory, exc) || exc || !factory || !factory->IsFunction()) {
      return false;
    }
    const std::string channel = (script_name == "dew-passwords") ? "dew.passwords" : "dew.autofill";
    CefRefPtr<CefV8Value> rand_fn = CreateNativeRandFn();
    CefRefPtr<CefV8Value> post_fn = CreateNativeFieldPostFn(channel, fkey);
    CefRefPtr<CefV8Value> norm_fn = (script_name == "dew-autofill") ? CreateNativeNormFn() : CefV8Value::CreateNull();
    CefRefPtr<CefV8Value> set_fn = CreateNativeFieldSetFn(fkey);
    CefRefPtr<CefV8Value> focus_fn = CreateNativeFieldFocusFn(fkey);
    CefRefPtr<CefV8Value> vis_fn = CreateNativeFieldVisibilityFn(fkey);
    CefRefPtr<CefV8Value> form_fn = (script_name == "dew-passwords") ? CreateNativeFieldFormFn(fkey) : CefV8Value::CreateNull();
    ret = factory->ExecuteFunction(nullptr, {rand_fn, post_fn, norm_fn, set_fn, focus_fn, vis_fn, form_fn});
    if (!ret || factory->HasException()) {
      exc = factory->GetException();
      factory->ClearException();
      return false;
    }
    return true;
  }

  CefRefPtr<Bridge> EnsureDewBridge(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context> context) {
    const std::string fkey = frame ? frame->GetIdentifier().ToString() : std::string();
    const std::string sec_origin = LookupContextSecurityOrigin(fkey, context);
    CefRefPtr<Bridge> bridge = new Bridge(sec_origin);
    CefRefPtr<CefV8Value> global = context->GetGlobal();
    if (global && global->HasValue("dew")) {
      return bridge;
    }
    // window.dew.postMessage(name, body)
    CefRefPtr<CefV8Value> dew = CefV8Value::CreateObject(nullptr, nullptr);
    dew->SetValue("postMessage", CefV8Value::CreateFunction("postMessage", bridge),
                  static_cast<cef_v8_propertyattribute_t>(V8_PROPERTY_ATTRIBUTE_READONLY | V8_PROPERTY_ATTRIBUTE_DONTDELETE));
    if (browser) {
      auto data = browsers_.find(browser->GetIdentifier());
      if (data != browsers_.end() && NativeFormSignalActive(data->second)) {
        dew->SetValue("nativeFormSignal", CefV8Value::CreateInt(1),
                      static_cast<cef_v8_propertyattribute_t>(V8_PROPERTY_ATTRIBUTE_READONLY | V8_PROPERTY_ATTRIBUTE_DONTDELETE));
      }
      if (data != browsers_.end() && frame->IsMain() && UsesFieldWatch(data->second)) {
        std::string report = NativeFormSignalReport(data->second);
        if (report != data->second.last_nfs_report) {
          data->second.last_nfs_report = report;
          CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create(kMsgNativeFormSignal);
          msg->GetArgumentList()->SetString(0, report);
          frame->SendProcessMessage(PID_BROWSER, msg);
        }
      }
    }
    if (global) {
      global->SetValue("dew", dew,
                       static_cast<cef_v8_propertyattribute_t>(V8_PROPERTY_ATTRIBUTE_READONLY | V8_PROPERTY_ATTRIBUTE_DONTENUM |
                                                               V8_PROPERTY_ATTRIBUTE_DONTDELETE));
    }
    return bridge;
  }

  bool IsZeroJSSubframeEligible(int browser_id,
                                const std::string& frame_key,
                                const std::string& url,
                                const std::string& sec_origin) const {
    static const bool kMediaEager = getenv("DEW_MEDIA_EAGER") != nullptr;
    if (kMediaEager || eager_fields_on_context_created_.find(frame_key) != eager_fields_on_context_created_.end()) {
      return false;
    }
    if (url.rfind("chrome-extension://", 0) == 0) {
      return false;
    }
    auto it = browsers_.find(browser_id);
    if (it == browsers_.end()) {
      return false;
    }
    const BrowserData& d = it->second;
    if (d.speculative_preload == 1) {
      return false;
    }
    const bool late_fields = !kFieldsInjectStart && NativeFormSignalActive(d);
    const ParsedURLParts parsed_url = ParseURLView(url);
    const bool is_http_or_https = parsed_url.valid && (parsed_url.scheme == "http" || parsed_url.scheme == "https");
    for (const auto& s : BuiltInWebStoreScripts()) {
      if (!SkipScript(s.name) && ScriptApplies(s, parsed_url, is_http_or_https, /*is_main=*/false)) {
        return false;
      }
    }
    if (d.scripts) {
      for (const auto& s : *d.scripts) {
        if (SkipScript(s.name) ||
            !FieldScriptApplies(s, url, parsed_url, is_http_or_https, sec_origin, /*is_main=*/false)) {
          continue;
        }
        if (NativeBrokenLinkRepairActive() && s.name == "dew-broken-link-repair") {
          continue;
        }
        if (late_fields && s.start && s.prelude == kFieldsPrelude && s.prelude_source) {
          continue;
        }
        return false;
      }
    }
    return true;
  }

  PendingFields CollectSubframeFields(int browser_id, const std::string& url, const std::string& sec_origin) const {
    PendingFields pf;
    auto it = browsers_.find(browser_id);
    if (it == browsers_.end() || !it->second.scripts) {
      return pf;
    }
    const ParsedURLParts parsed_url = ParseURLView(url);
    const bool is_http_or_https = parsed_url.valid && (parsed_url.scheme == "http" || parsed_url.scheme == "https");
    for (const auto& s : *it->second.scripts) {
      if (SkipScript(s.name) ||
          !FieldScriptApplies(s, url, parsed_url, is_http_or_https, sec_origin, /*is_main=*/false)) {
        continue;
      }
      if (s.start && s.prelude == kFieldsPrelude && s.prelude_source) {
        if (!pf.prelude_source) {
          pf.prelude_source = s.prelude_source;
        }
        pf.scripts.push_back(s);
      }
    }
    return pf;
  }

  void EraseDeferredSubframeWake(std::string fkey) {
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      deferred_wake_tokens_.erase(FrameTokenKey{hi, lo});
    }
    deferred_subframe_wakes_.erase(fkey);
  }

  std::pair<uint64_t, bool> SetDeferredSubframeWake(const std::string& fkey, int browser_id) {
    auto [wit, inserted] =
        deferred_subframe_wakes_.emplace(fkey, DeferredSubframeWake{browser_id, ++next_deferred_wake_gen_});
    if (inserted) {
      uint64_t hi = 0, lo = 0;
      if (ParseFrameTokenHex(fkey, &hi, &lo)) {
        deferred_wake_tokens_[FrameTokenKey{hi, lo}] = fkey;
      }
    }
    return {wit->second.gen, inserted};
  }

  void SetPendingFields(const std::string& fkey, PendingFields pf, bool keep_hooks = false) {
    if (!keep_hooks) {
      EraseFieldsHooks(fkey);
    }
    pending_fields_[fkey] = std::move(pf);
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      pending_fields_tokens_[FrameTokenKey{hi, lo}] = fkey;
    }
  }

  void ErasePendingFields(std::string fkey) {
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      pending_fields_tokens_.erase(FrameTokenKey{hi, lo});
    }
    pending_fields_.erase(fkey);
  }

  void SetNoFieldScripts(const std::string& fkey, CefRefPtr<CefV8Context> ctx, int version) {
    no_field_scripts_[fkey] = EmptySubframeFields{std::move(ctx), version};
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      no_field_scripts_tokens_[FrameTokenKey{hi, lo}] = fkey;
    }
  }

  void EraseNoFieldScripts(std::string fkey) {
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      no_field_scripts_tokens_.erase(FrameTokenKey{hi, lo});
    }
    no_field_scripts_.erase(fkey);
  }

  struct FieldsHooks {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> bootstrap_rebind;
    CefRefPtr<CefV8Value> bootstrap_wake;
    CefRefPtr<CefV8Value> bootstrap_arm;
    CefRefPtr<CefV8Value> fields_obj;
    CefRefPtr<CefV8Value> fields_rebind;
    CefRefPtr<CefV8Value> fields_wake;
    CefRefPtr<CefV8Value> passwords_obj;
    CefRefPtr<CefV8Value> passwords_rebind;
    CefRefPtr<CefV8Value> passwords_focus;
    CefRefPtr<CefV8Value> passwords_dispatch;
    CefRefPtr<CefV8Value> passwords_stream_ok;
    CefRefPtr<CefV8Value> passwords_agent_stream;
    CefRefPtr<CefV8Value> passwords_repost;
    CefRefPtr<CefV8Value> autofill_obj;
    CefRefPtr<CefV8Value> autofill_rebind;
    CefRefPtr<CefV8Value> autofill_focus;
    CefRefPtr<CefV8Value> autofill_dispatch;
    CefRefPtr<CefV8Value> autofill_stream_ok;
    CefRefPtr<CefV8Value> autofill_repost;
    uint64_t stream_gen = 1;
    bool installing = false;
    // Renderer-owned 128-bit document-stream nonce (never exposed to page JS; rotated on RebindFieldsForFrame).
    std::string doc_stream_nonce;
    // Outgoing nonce held briefly during RebindFieldsForFrame so retiring submit/reset captures match the old binding.
    std::string retiring_doc_nonce;
    std::string native_stream_token;
    CefRefPtr<CefV8Value> stream_doc_el;
    CefRefPtr<CefV8Value> autofill_stream_doc_el;
  };

  static bool IsKnownFieldScript(const std::string& name) {
    return name == kFieldsPrelude || name == "dew-passwords" || name == "dew-autofill";
  }

  FieldsHooks& EnsureFieldsHooks(const std::string& fkey, CefRefPtr<CefV8Context> ctx) {
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsSame(ctx)) {
      FieldsHooks fresh;
      fresh.context = ctx;
      fresh.doc_stream_nonce = NativeRandomHex(16);
      it = fields_hooks_.insert_or_assign(fkey, std::move(fresh)).first;
    } else if (it->second.doc_stream_nonce.empty()) {
      it->second.doc_stream_nonce = NativeRandomHex(16);
    }
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      fields_hooks_tokens_[FrameTokenKey{hi, lo}] = fkey;
    }
    return it->second;
  }

  // Reads the private callback tuple returned as a fresh JS array literal `[api, rebind, ...]` (constructed via
  // CreateDataProperty without calling Object.freeze or Array.prototype accessors, immune to pre-install page JS).
  void CaptureFieldScriptHooks(const std::string& fkey,
                               CefRefPtr<CefV8Context> ctx,
                               const std::string& name,
                               CefRefPtr<CefV8Value> ret) {
    if (!ctx || !ctx->IsValid() || !ret || !ret->IsArray()) {
      return;
    }
    const int len = ret->GetArrayLength();
    FieldsHooks& h = EnsureFieldsHooks(fkey, ctx);
    if (name == kFieldsPrelude && len >= 3) {
      h.fields_obj = ret->GetValue(0);
      CefRefPtr<CefV8Value> rb = ret->GetValue(1);
      if (rb && rb->IsFunction()) {
        h.fields_rebind = rb;
      }
      CefRefPtr<CefV8Value> wk = ret->GetValue(2);
      if (wk && wk->IsFunction()) {
        h.fields_wake = wk;
      }
    } else if (name == "dew-passwords" && len >= 8) {
      h.passwords_obj = ret->GetValue(0);
      CefRefPtr<CefV8Value> rb = ret->GetValue(1);
      if (rb && rb->IsFunction()) {
        h.passwords_rebind = rb;
      }
      CefRefPtr<CefV8Value> fa = ret->GetValue(2);
      if (fa && fa->IsFunction()) {
        h.passwords_focus = fa;
      }
      CefRefPtr<CefV8Value> dp = ret->GetValue(3);
      if (dp && dp->IsFunction()) {
        h.passwords_dispatch = dp;
      }
      CefRefPtr<CefV8Value> ok = ret->GetValue(4);
      if (ok && ok->IsFunction()) {
        h.passwords_stream_ok = ok;
      }
      CefRefPtr<CefV8Value> as = ret->GetValue(5);
      if (as && as->IsFunction()) {
        h.passwords_agent_stream = as;
      }
      CefRefPtr<CefV8Value> sr = ret->GetValue(6);
      CefRefPtr<CefV8Value> rp = ret->GetValue(7);
      if (rp && rp->IsFunction()) {
        h.passwords_repost = rp;
      }
      if (sr && sr->IsFunction()) {
        sr->ExecuteFunction(nullptr, {CreateNativeRandFn()});
      }
      RecordFieldStreamDocEl(fkey, ctx, /*is_passwords=*/true);
    } else if (name == "dew-autofill" && len >= 7) {
      h.autofill_obj = ret->GetValue(0);
      CefRefPtr<CefV8Value> rb = ret->GetValue(1);
      if (rb && rb->IsFunction()) {
        h.autofill_rebind = rb;
      }
      CefRefPtr<CefV8Value> fa = ret->GetValue(2);
      if (fa && fa->IsFunction()) {
        h.autofill_focus = fa;
      }
      CefRefPtr<CefV8Value> dp = ret->GetValue(3);
      if (dp && dp->IsFunction()) {
        h.autofill_dispatch = dp;
      }
      CefRefPtr<CefV8Value> ok = ret->GetValue(4);
      if (ok && ok->IsFunction()) {
        h.autofill_stream_ok = ok;
      }
      CefRefPtr<CefV8Value> sr = ret->GetValue(5);
      CefRefPtr<CefV8Value> rp = ret->GetValue(6);
      if (rp && rp->IsFunction()) {
        h.autofill_repost = rp;
      }
      if (sr && sr->IsFunction()) {
        sr->ExecuteFunction(nullptr, {CreateNativeRandFn()});
      }
      RecordFieldStreamDocEl(fkey, ctx, /*is_passwords=*/false);
    }
  }

  bool HasFieldScriptHook(const std::string& fkey, CefRefPtr<CefV8Context> ctx, const std::string& name) const {
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !ctx || !it->second.context->IsSame(ctx)) {
      return false;
    }
    if (name == kFieldsPrelude) {
      return it->second.fields_rebind != nullptr && it->second.fields_wake != nullptr;
    }
    if (name == "dew-passwords") {
      return it->second.passwords_rebind != nullptr && it->second.passwords_dispatch != nullptr;
    }
    if (name == "dew-autofill") {
      return it->second.autofill_rebind != nullptr && it->second.autofill_dispatch != nullptr;
    }
    return false;
  }

  bool HasAnyFieldHooks(const std::string& fkey, CefRefPtr<CefV8Context> ctx) const {
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !ctx || !it->second.context->IsSame(ctx)) {
      return false;
    }
    const FieldsHooks& h = it->second;
    return h.bootstrap_rebind != nullptr || h.bootstrap_wake != nullptr || h.fields_rebind != nullptr ||
           h.fields_wake != nullptr || h.passwords_rebind != nullptr || h.autofill_rebind != nullptr;
  }

  void ClearBootstrapHooks(const std::string& fkey, CefRefPtr<CefV8Context> ctx) {
    auto it = fields_hooks_.find(fkey);
    if (it != fields_hooks_.end() && it->second.context && ctx && it->second.context->IsSame(ctx)) {
      it->second.bootstrap_rebind = nullptr;
      it->second.bootstrap_wake = nullptr;
      it->second.bootstrap_arm = nullptr;
    }
  }

  void RemovePendingSubmitReply(const std::string& fkey, PendingSubmitReply* raw) {
    auto it = pending_submit_replies_.find(fkey);
    if (it == pending_submit_replies_.end()) {
      return;
    }
    auto& vec = it->second;
    vec.erase(std::remove_if(vec.begin(), vec.end(),
                             [raw](const std::shared_ptr<PendingSubmitReply>& p) { return !p || p.get() == raw; }),
              vec.end());
    if (vec.empty()) {
      pending_submit_replies_.erase(it);
    }
  }

  void FlushPendingSubmitReplies(const std::string& fkey, CefRefPtr<CefV8Context> matching_ctx = nullptr) {
    auto it = pending_submit_replies_.find(fkey);
    if (it == pending_submit_replies_.end()) {
      return;
    }
    std::vector<std::shared_ptr<PendingSubmitReply>> to_flush;
    auto& vec = it->second;
    for (auto vit = vec.begin(); vit != vec.end();) {
      if (!*vit) {
        vit = vec.erase(vit);
      } else if (!matching_ctx || ((*vit)->context && (*vit)->context->IsSame(matching_ctx))) {
        to_flush.push_back(*vit);
        vit = vec.erase(vit);
      } else {
        ++vit;
      }
    }
    if (vec.empty()) {
      pending_submit_replies_.erase(it);
    }
    for (auto& p : to_flush) {
      p->Send(false, true);
    }
  }

  void EraseFieldsHooks(std::string fkey) {
    FlushPendingSubmitReplies(fkey);
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      const FrameTokenKey key{hi, lo};
      fields_hooks_tokens_.erase(key);
      pending_nested_resets_.erase(key);
      deferred_form_reset_gen_.erase(key);
    }
    fields_hooks_.erase(fkey);
  }

  void BeginFieldsInstall(const std::string& fkey, CefRefPtr<CefV8Context> ctx) {
    FieldsHooks& h = EnsureFieldsHooks(fkey, ctx);
    h.installing = true;
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      const FrameTokenKey key{hi, lo};
      installing_fields_.insert(key);
      intervening_install_resets_.erase(key);
    }
  }

  void EndFieldsInstall(const std::string& fkey, CefRefPtr<CefV8Context> ctx, bool keep_hooks) {
    auto hit = fields_hooks_.find(fkey);
    if (hit != fields_hooks_.end()) {
      hit->second.installing = false;
    }
    bool had_intervening_reset = false;
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(fkey, &hi, &lo)) {
      const FrameTokenKey key{hi, lo};
      installing_fields_.erase(key);
      had_intervening_reset = intervening_install_resets_.erase(key) > 0;
    }
    if (!keep_hooks) {
      EraseFieldsHooks(fkey);
    } else if (had_intervening_reset && ctx && ctx->IsValid()) {
      (void)RebindFieldsForFrame(fkey);
    }
  }

  void NotifyActiveFocusInEnteredContext(const std::string& fkey,
                                         CefRefPtr<CefV8Context> ctx,
                                         bool notify_passwords = true,
                                         bool notify_autofill = true) {
    if (!ctx || !ctx->IsValid()) {
      return;
    }
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsSame(ctx)) {
      return;
    }
    FieldsHooks h = it->second;
    if (notify_passwords && h.passwords_focus && h.passwords_focus->IsFunction()) {
      h.passwords_focus->ExecuteFunction(h.passwords_obj, {});
    }
    if (notify_autofill && h.autofill_focus && h.autofill_focus->IsFunction()) {
      h.autofill_focus->ExecuteFunction(h.autofill_obj, {});
    }
  }

  bool RebindFieldsForFrame(const std::string& fkey) {
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end()) {
      return false;
    }
    it->second.stream_gen++;
    it->second.retiring_doc_nonce = it->second.doc_stream_nonce;
    it->second.doc_stream_nonce = NativeRandomHex(16);
    it->second.native_stream_token.clear();
    it->second.stream_doc_el = nullptr;
    it->second.autofill_stream_doc_el = nullptr;
    const uint64_t new_gen = it->second.stream_gen;
    FieldsHooks h = it->second;
    if (!h.context || !h.context->IsValid() || !h.context->Enter()) {
      it->second.retiring_doc_nonce.clear();
      return false;
    }
    bool rebound_any = false;
    if (h.bootstrap_rebind && h.bootstrap_rebind->IsFunction()) {
      rebound_any = true;
      h.bootstrap_rebind->ExecuteFunction(nullptr, {});
    }
    if (h.fields_rebind && h.fields_rebind->IsFunction()) {
      rebound_any = true;
      h.fields_rebind->ExecuteFunction(h.fields_obj, {});
    }
    if (h.passwords_rebind && h.passwords_rebind->IsFunction()) {
      rebound_any = true;
      h.passwords_rebind->ExecuteFunction(h.passwords_obj, {});
    }
    if (h.autofill_rebind && h.autofill_rebind->IsFunction()) {
      rebound_any = true;
      h.autofill_rebind->ExecuteFunction(h.autofill_obj, {});
    }
    h.context->Exit();
    auto after = fields_hooks_.find(fkey);
    if (after != fields_hooks_.end() && after->second.stream_gen == new_gen) {
      after->second.retiring_doc_nonce.clear();
    }
    return rebound_any;
  }

  void InvokeEngineWakeForFrame(const std::string& fkey, CefRefPtr<CefV8Context> ctx, bool already_entered = false) {
    auto it = fields_hooks_.find(fkey);
    if (it == fields_hooks_.end() || !it->second.context || !it->second.context->IsValid()) {
      return;
    }
    if (ctx && !it->second.context->IsSame(ctx)) {
      return;
    }
    const FieldsHooks& hooks = it->second;
    // While any sibling field script is still pending (e.g. partial install failure), prioritize bootstrap_wake so
    // future engine wakes retry installing the missing script rather than waking only FieldDetector.
    const bool has_pending = pending_fields_.find(fkey) != pending_fields_.end();
    const CefRefPtr<CefV8Value> fn =
        (has_pending && hooks.bootstrap_wake && hooks.bootstrap_wake->IsFunction())
            ? hooks.bootstrap_wake
            : (hooks.fields_wake ? hooks.fields_wake : hooks.bootstrap_wake);
    if (!fn || !fn->IsFunction()) {
      return;
    }
    // The JavaScript callback may remove this frame's hooks. Retain the handles the wake uses across the call.
    const CefRefPtr<CefV8Context> context = hooks.context;
    const CefRefPtr<CefV8Value> receiver = (fn == hooks.fields_wake) ? hooks.fields_obj : nullptr;
    if (!already_entered && !context->Enter()) {
      return;
    }
    fn->ExecuteFunction(receiver, {});
    if (!already_entered) {
      context->Exit();
    }
  }

  bool ArmSubframeFields(int browser_id, CefRefPtr<CefFrame> frame, const char* reason, bool replay_focusin) {
    if (!frame || !frame->IsValid() || frame->IsMain()) {
      return false;
    }
    const std::string fkey = frame->GetIdentifier().ToString();
    EraseDeferredSubframeWake(fkey);
    CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
    if (!ctx || !ctx->IsValid()) {
      return false;
    }
    // Check already-armed FIRST before walking ancestors, sending IPCs, or collecting scripts.
    auto armed_it = armed_subframe_fields_.find(fkey);
    if (armed_it != armed_subframe_fields_.end() && armed_it->second && armed_it->second->IsValid() &&
        armed_it->second->IsSame(ctx)) {
      if (reason && strcmp(reason, "engine") == 0) {
        InvokeEngineWakeForFrame(fkey, ctx);
      }
      return true;
    }
    auto bit = browsers_.find(browser_id);
    const int scripts_version = (bit != browsers_.end()) ? bit->second.version : -1;
    auto nfs_it = no_field_scripts_.find(fkey);
    if (nfs_it != no_field_scripts_.end() && nfs_it->second.version == scripts_version && nfs_it->second.context &&
        nfs_it->second.context->IsValid() && nfs_it->second.context->IsSame(ctx)) {
      return false;
    }
    CefRefPtr<CefBrowser> browser = FirstLiveBrowser(browser_id);
    if (browser && RunsWithoutDew(browser, frame, ctx)) {
      return false;
    }
    // Check applicable field scripts BEFORE walking ancestors or sending dew.armAncestors so a frame with no field
    // scripts never wakes ancestors or sends cross-process IPCs on repeated focus/click events.
    const std::string sec_origin = LookupContextSecurityOrigin(fkey, ctx);
    PendingFields pf = CollectSubframeFields(browser_id, frame->GetURL().ToString(), sec_origin);
    if (pf.scripts.empty()) {
      SetNoFieldScripts(fkey, ctx, scripts_version);
      return false;
    }
    const bool is_ancestor_relay = reason && strcmp(reason, "ancestor") == 0;
    // Nested iframe relay: walk EVERY local non-main ancestor (same-process grandparent/great-grandparent chains),
    // and if the chain crosses into a remote (OOPIF) ancestor ask the browser process to arm all remote ancestors
    // and reply dew.ancestorsArmed once every ancestor acknowledges.
    if (!is_ancestor_relay) {
      bool has_remote_ancestor = false;
      for (CefRefPtr<CefFrame> anc = frame->GetParent(); ; anc = anc->GetParent()) {
        if (!anc || !anc->IsValid()) {
          has_remote_ancestor = true;
          break;
        }
        if (anc->IsMain()) {
          break;
        }
        (void)ArmSubframeFields(browser_id, anc, "ancestor", /*replay_focusin=*/false);
      }
      if (has_remote_ancestor) {
        CefRefPtr<CefProcessMessage> m = CefProcessMessage::Create(kMsgArmAncestors);
        m->GetArgumentList()->SetInt(0, ++arm_ancestors_req_id_);
        frame->SendProcessMessage(PID_BROWSER, m);
      }
    }
    if (arming_subframe_fields_.find(fkey) != arming_subframe_fields_.end()) {
      return false;
    }
    if (!ctx->Enter()) {
      return false;
    }
    arming_subframe_fields_.insert(fkey);
    const bool is_engine = reason && strcmp(reason, "engine") == 0;
    CefRefPtr<CefV8Value> global = ctx->GetGlobal();
    const bool had_fields_before = HasFieldScriptHook(fkey, ctx, kFieldsPrelude);
    const bool had_pw_before = HasFieldScriptHook(fkey, ctx, "dew-passwords");
    const bool had_af_before = HasFieldScriptHook(fkey, ctx, "dew-autofill");
    (void)EnsureDewBridge(browser, frame, ctx);
    if (global) {
      global->SetValue("__dewFieldsLateReason", CefV8Value::CreateString(reason ? reason : ""), V8_PROPERTY_ATTRIBUTE_DONTENUM);
      global->SetValue("__dewFieldsPendingWakes", CefV8Value::CreateInt(is_engine ? 1 : 0), V8_PROPERTY_ATTRIBUTE_DONTENUM);
    }
    BeginFieldsInstall(fkey, ctx);
    const EvalFieldsResult res = EvaluatePendingFields(fkey, ctx, pf);
    if (global) {
      global->DeleteValue("__dewFieldsLateReason");
      global->DeleteValue("__dewFieldsPendingWakes");
    }
    EndFieldsInstall(fkey, ctx, res.any_installed || HasAnyFieldHooks(fkey, ctx));
    if (res.all_ok) {
      armed_subframe_fields_[fkey] = ctx;
    }
    if (res.any_installed && replay_focusin) {
      NotifyActiveFocusInEnteredContext(fkey, ctx, !had_pw_before, !had_af_before);
    }
    if (is_engine && had_fields_before) {
      InvokeEngineWakeForFrame(fkey, ctx, /*already_entered=*/true);
    }
    arming_subframe_fields_.erase(fkey);
    ctx->Exit();
    return res.all_ok;
  }

  void ArmFrameMedia(int browser_id, CefRefPtr<CefFrame> frame, bool drm_watch) {
    if (!frame || !frame->IsValid()) {
      return;
    }
    const std::string fkey = frame->GetIdentifier().ToString();
    if (media_arming_in_progress_.find(fkey) != media_arming_in_progress_.end()) {
      return;
    }
    CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
    if (!ctx || !ctx->IsValid()) {
      return;
    }
    CefRefPtr<CefBrowser> browser = FirstLiveBrowser(browser_id);
    if (browser && RunsWithoutDew(browser, frame, ctx)) {
      return;
    }
    auto existing = media_controls_.find(fkey);
    if (existing != media_controls_.end() && existing->second.context && existing->second.context->IsSame(ctx)) {
      return;
    }
    if (!ctx->Enter()) {
      return;
    }
    CefRefPtr<Bridge> bridge = EnsureDewBridge(browser, frame, ctx);
    InstallFullMediaObserver(ctx, fkey, nullptr, bridge, /*from_keeper=*/true, /*native_media_hook=*/true, drm_watch);
    ctx->Exit();
  }

  class DeferredSubframeWakeTask : public CefTask {
   public:
    DeferredSubframeWakeTask(CefRefPtr<HelperApp> app, int browser_id, std::string frame_key, uint64_t gen)
        : app_(std::move(app)), browser_id_(browser_id), frame_key_(std::move(frame_key)), gen_(gen) {}
    void Execute() override {
      if (app_) {
        app_->FlushDeferredSubframeWake(browser_id_, frame_key_, gen_);
      }
    }

   private:
    CefRefPtr<HelperApp> app_;
    int browser_id_;
    std::string frame_key_;
    uint64_t gen_;
    IMPLEMENT_REFCOUNTING(DeferredSubframeWakeTask);
  };

  void ScheduleDeferredSubframeWakeTimer(int browser_id, const std::string& fkey, uint64_t gen) {
    CefPostDelayedTask(TID_RENDERER, new DeferredSubframeWakeTask(this, browser_id, fkey, gen), 3500);
  }

  void FlushDeferredSubframeWake(int browser_id, const std::string& fkey, uint64_t gen) {
    auto wit = deferred_subframe_wakes_.find(fkey);
    if (wit == deferred_subframe_wakes_.end() || wit->second.browser_id != browser_id || wit->second.gen != gen) {
      return;
    }
    auto bit = browsers_.find(browser_id);
    if (bit != browsers_.end() && bit->second.shown == 0) {
      return;
    }
    EraseDeferredSubframeWake(fkey);
    CefRefPtr<CefBrowser> browser = FirstLiveBrowser(browser_id);
    CefRefPtr<CefFrame> frame = browser ? browser->GetFrameByIdentifier(fkey) : nullptr;
    if (browser && frame && frame->IsValid() && !frame->IsMain() && !RunsWithoutDewAtLoadStart(browser, frame)) {
      ArmSubframeFields(browser_id, frame, "engine", /*replay_focusin=*/false);
    }
  }

  void FlushDeferredSubframeWakesForBrowser(CefRefPtr<CefBrowser> browser, int browser_id) {
    if (!browser) {
      return;
    }
    std::vector<std::string> ready;
    std::vector<std::pair<std::string, uint64_t>> still_loading;
    for (const auto& entry : deferred_subframe_wakes_) {
      if (entry.second.browser_id != browser_id) {
        continue;
      }
      if (loading_subframes_.find(entry.first) != loading_subframes_.end()) {
        still_loading.emplace_back(entry.first, entry.second.gen);
      } else {
        ready.push_back(entry.first);
      }
    }
    for (const std::string& fkey : ready) {
      EraseDeferredSubframeWake(fkey);
      CefRefPtr<CefFrame> frame = browser->GetFrameByIdentifier(fkey);
      if (frame && frame->IsValid() && !frame->IsMain() && !RunsWithoutDewAtLoadStart(browser, frame)) {
        ArmSubframeFields(browser_id, frame, "engine", /*replay_focusin=*/false);
      }
    }
    for (const auto& item : still_loading) {
      ScheduleDeferredSubframeWakeTimer(browser_id, item.first, item.second);
    }
  }

  class DeferredFormResetTask : public CefTask {
   public:
    DeferredFormResetTask(CefRefPtr<HelperApp> app, uint64_t hi, uint64_t lo, uint64_t gen)
        : app_(std::move(app)), hi_(hi), lo_(lo), gen_(gen) {}
    void Execute() override {
      if (app_) {
        app_->FlushDeferredFormReset(hi_, lo_, gen_);
      }
    }

   private:
    CefRefPtr<HelperApp> app_;
    uint64_t hi_;
    uint64_t lo_;
    uint64_t gen_;
    IMPLEMENT_REFCOUNTING(DeferredFormResetTask);
  };

  void FlushDeferredFormReset(uint64_t hi, uint64_t lo, uint64_t gen) {
    const FrameTokenKey key{hi, lo};
    auto it = deferred_form_reset_gen_.find(key);
    if (it == deferred_form_reset_gen_.end() || it->second != gen) {
      return;
    }
    deferred_form_reset_gen_.erase(it);
    if (pending_nested_resets_.erase(key) > 0) {
      OnNativeFormReset(hi, lo);
    }
  }

  void OnNativeFormReset(uint64_t hi, uint64_t lo) {
    const FrameTokenKey key{hi, lo};
    if (auto dit = deferred_wake_tokens_.find(key); dit != deferred_wake_tokens_.end()) {
      deferred_subframe_wakes_.erase(dit->second);
      deferred_wake_tokens_.erase(dit);
    }
    if (auto nit = no_field_scripts_tokens_.find(key); nit != no_field_scripts_tokens_.end()) {
      no_field_scripts_.erase(nit->second);
      no_field_scripts_tokens_.erase(nit);
    }
    if (installing_fields_.find(key) != installing_fields_.end()) {
      intervening_install_resets_.insert(key);
    }
    if (!active_form_resets_.insert(key).second) {
      pending_nested_resets_.insert(key);
      return;
    }
    deferred_form_reset_gen_.erase(key);
    // Rebind synchronously at the end of Document::open() (after Blink erased all Document and Window listeners and
    // before caller JS resumes) using only helper-owned V8 callback handles captured when Dew's own scripts installed
    // (never probing page-accessible properties and never invoking page code in "Run without Dew"). If page JS
    // re-entered Document::open() during rebind(), run again (up to 4 synchronous passes, then continue on a
    // generation-checked task if a finite nested reset is still pending).
    for (int attempt = 0; attempt < 4; ++attempt) {
      pending_nested_resets_.erase(key);
      auto hit = fields_hooks_tokens_.find(key);
      if (hit == fields_hooks_tokens_.end()) {
        break;
      }
      const std::string fkey = hit->second;
      int browser_id = -1;
      CefRefPtr<CefFrame> reset_frame = LookupFrame(hi, lo, &browser_id);
      if (reset_frame) {
        if (CefRefPtr<CefBrowser> b = FirstLiveBrowser(browser_id); b && RunsWithoutDewAtLoadStart(b, reset_frame)) {
          EraseFieldsHooks(fkey);
          ErasePendingFields(fkey);
          break;
        }
      }
      if (!RebindFieldsForFrame(fkey)) {
        break;
      }
      if (pending_nested_resets_.find(key) == pending_nested_resets_.end()) {
        break;
      }
    }
    if (pending_nested_resets_.find(key) != pending_nested_resets_.end()) {
      const uint64_t gen = ++next_form_reset_task_gen_;
      deferred_form_reset_gen_[key] = gen;
      CefPostTask(TID_RENDERER, new DeferredFormResetTask(this, hi, lo, gen));
    }
    active_form_resets_.erase(key);
  }

  void OnNativeFormWake(uint64_t hi, uint64_t lo) {
    int browser_id = -1;
    CefRefPtr<CefFrame> frame = LookupFrame(hi, lo, &browser_id);
    if (!frame) {
      return;
    }
    if (CefRefPtr<CefBrowser> b = FirstLiveBrowser(browser_id); b && RunsWithoutDewAtLoadStart(b, frame)) {
      return;
    }
    const std::string fkey = frame->GetIdentifier().ToString();
    if (!frame->IsMain() && NativeSubframeBootstrapActive() && pending_fields_.find(fkey) == pending_fields_.end()) {
      // Match kBootFieldsKeeper's defer rules: while the page is hidden or the subframe is still loading, hold the
      // engine wake in C++ (without realizing V8 or compiling field scripts) until visible + loaded (or 3.5 s timer).
      auto armed_it = armed_subframe_fields_.find(fkey);
      if (armed_it != armed_subframe_fields_.end() && armed_it->second && armed_it->second->IsValid()) {
        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
        if (ctx && ctx->IsValid() && armed_it->second->IsSame(ctx)) {
          InvokeEngineWakeForFrame(fkey, ctx);
          return;
        }
      }
      auto bit = browsers_.find(browser_id);
      const bool hidden = bit != browsers_.end() && bit->second.shown == 0;
      const bool loading = loading_subframes_.find(fkey) != loading_subframes_.end();
      if (hidden || loading) {
        const auto [gen, inserted] = SetDeferredSubframeWake(fkey, browser_id);
        if (inserted && loading && !hidden) {
          ScheduleDeferredSubframeWakeTimer(browser_id, fkey, gen);
        }
        return;
      }
      ArmSubframeFields(browser_id, frame, "engine", /*replay_focusin=*/false);
      return;
    }
    InvokeEngineWakeForFrame(fkey, frame->GetV8Context());
  }

  void OnNativeTrustedInput(uint64_t hi, uint64_t lo) {
    if (kNoEditObserver) {
      return;
    }
    int browser_id = -1;
    CefRefPtr<CefFrame> frame = LookupFrame(hi, lo, &browser_id);
    if (!frame) {
      return;
    }
    if (CefRefPtr<CefBrowser> b = FirstLiveBrowser(browser_id); b && RunsWithoutDewAtLoadStart(b, frame)) {
      return;
    }
    const std::string url = frame->GetURL().ToString();
    if (IsWeb(url) || IsBlankFrameOfWebPage(frame)) {
      frame->SendProcessMessage(PID_BROWSER, CefProcessMessage::Create(kMsgEdited));
    }
  }

  void OnNativeFormSubmit(uint64_t hi, uint64_t lo, int kind) {
    if (!NativeSubframeBootstrapActive()) {
      return;
    }
    int browser_id = -1;
    CefRefPtr<CefFrame> frame = LookupFrame(hi, lo, &browser_id);
    if (!frame || frame->IsMain()) {
      return;
    }
    if (CefRefPtr<CefBrowser> b = FirstLiveBrowser(browser_id); b && RunsWithoutDewAtLoadStart(b, frame)) {
      return;
    }
    const char* reason = kind == 2 ? "keydown" : (kind == 1 ? "pointerdown" : "submit");
    ArmSubframeFields(browser_id, frame, reason, /*replay_focusin=*/kind != 0);
  }

  void OnNativeMediaWake(uint64_t hi, uint64_t lo, int /*kind*/) {
    if (kNoMediaObserver) {
      return;
    }
    int browser_id = -1;
    CefRefPtr<CefFrame> frame = LookupFrame(hi, lo, &browser_id);
    if (!frame) {
      return;
    }
    if (CefRefPtr<CefBrowser> b = FirstLiveBrowser(browser_id); b && RunsWithoutDewAtLoadStart(b, frame)) {
      return;
    }
    const std::string url = frame->GetURL().ToString();
    if (!IsWeb(url) && !IsBlankFrameOfWebPage(frame)) {
      return;
    }
    auto bit = browsers_.find(browser_id);
    const bool drm_watch = bit != browsers_.end() && bit->second.drm_watch > 0;
    ArmFrameMedia(browser_id, frame, drm_watch);
  }

  bool HasBrokenLinkScript(int browser_id, const std::string& url, bool is_main) const {
    if (SkipScript("dew-broken-link-repair")) {
      return false;
    }
    auto it = browsers_.find(browser_id);
    if (it == browsers_.end() || !it->second.scripts) {
      return false;
    }
    const ParsedURLParts parsed_url = ParseURLView(url);
    const bool is_http_or_https = parsed_url.valid && (parsed_url.scheme == "http" || parsed_url.scheme == "https");
    for (const auto& s : *it->second.scripts) {
      if (s.name == "dew-broken-link-repair" && ScriptApplies(s, parsed_url, is_http_or_https, is_main)) {
        return true;
      }
    }
    return false;
  }

  void PushFrameNativeHooks(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, bool without_dew) const {
    SetFrameNativeHooksFn fn = NativeBootstrap().set_frame_native_hooks;
    if (!fn || !frame || !frame->IsValid()) {
      return;
    }
    uint64_t hi = 0, lo = 0;
    if (!ParseFrameTokenHex(frame->GetIdentifier().ToString(), &hi, &lo)) {
      return;
    }
    int flags = 0;
    if (!without_dew && browser) {
      const std::string url = frame->GetURL().ToString();
      const bool is_web = IsWeb(url);
      const bool is_blank_web = !is_web && IsBlankFrameOfWebPage(frame);
      if (NativeBrokenLinkRepairActive() && HasBrokenLinkScript(browser->GetIdentifier(), url, frame->IsMain())) {
        flags |= kDewHookBrokenLink;
      }
      if (NativePrintHoldActive() && (is_web || is_blank_web)) {
        flags |= kDewHookPrintHold;
      }
    }
    fn(hi, lo, flags);
  }

  void PushBrowserNativeHooks(CefRefPtr<CefBrowser> browser) {
    if (!browser || !NativeBootstrap().set_frame_native_hooks) {
      return;
    }
    std::vector<CefString> ids;
    browser->GetFrameIdentifiers(ids);
    for (const CefString& id : ids) {
      const std::string fkey = id.ToString();
      CefRefPtr<CefFrame> frame = browser->GetFrameByIdentifier(fkey);
      if (!frame || !frame->IsValid()) {
        continue;
      }
      auto cit = context_created_.find(fkey);
      const bool without_dew =
          (cit != context_created_.end() && cit->second && cit->second->IsValid())
              ? RunsWithoutDew(browser, frame, cit->second)
              : RunsWithoutDewAtLoadStart(browser, frame);
      if (without_dew) {
        EraseFieldsHooks(fkey);
        ErasePendingFields(fkey);
      }
      PushFrameNativeHooks(browser, frame, without_dew);
    }
  }

  static void PushFrameShown(const std::string& frame_id, int shown) {
    SetFrameShownFn fn = NativeBootstrap().set_frame_shown;
    if (!fn) {
      return;
    }
    uint64_t hi = 0, lo = 0;
    if (ParseFrameTokenHex(frame_id, &hi, &lo)) {
      fn(hi, lo, shown);
    }
  }

  static void PushBrowserShown(CefRefPtr<CefBrowser> browser, int shown) {
    if (!browser || !NativeBootstrap().set_frame_shown) {
      return;
    }
    std::vector<CefString> ids;
    browser->GetFrameIdentifiers(ids);
    for (const CefString& id : ids) {
      PushFrameShown(id.ToString(), shown);
    }
  }

  // By main frame id, the document of the moment there (`OnLoadStart`; one per page, `main_frames_`): reached
  // DOMContentLoaded, and the engine's generation waiting to hear it (-1: none). Kept by frame: the engine asks a frame.
  struct MainContent {
    bool loaded = false;
    int waiting = -1;
  };
  std::map<int, BrowserData> browsers_;
  int cached_scripts_version_ = -1;
  std::shared_ptr<const std::vector<UserScript>> cached_scripts_;
  // Per frame, a print held in its document (kPrintHold): that document's context and the function to call once shown.
  struct PrintHoldWait {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> release;
  };
  std::map<std::string, PrintHoldWait> print_holds_;
  // Per frame, the document (context) that has the passkey stand-ins (kPasskeyGate).
  std::map<std::string, CefRefPtr<CefV8Context>> passkey_gates_;
  std::map<std::string, CefRefPtr<CefV8Context>> passkey_keepers_;
  // Per frame, the spare-preload notification wrapper (kSpareNotificationMute) sharing one WeakSet per V8 context.
  struct SpareNotifMute {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> wrap;
  };
  std::map<std::string, SpareNotifMute> spare_notif_mutes_;
  // Per frame, its document's media control (kMediaObserver): that document's context and the function to call.
  struct MediaControl {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> act;
  };
  std::map<std::string, MediaControl> media_controls_;
  std::map<std::string, WidthFitControl> width_fits_;
  std::map<std::string, CefRefPtr<CefV8Context>> pending_media_;
  // Per frame with a media keeper still waiting (pending_media_), the keeper's own arm (kFrameBootstrap's `call(9)`):
  // it restores the functions the keeper wrapped, then installs the full observer through `armMedia`.
  struct KeeperArm {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> arm;
  };
  std::map<std::string, KeeperArm> keeper_arms_;
  std::map<std::string, CefRefPtr<CefV8Context>> pending_colors_;
  std::map<std::string, PendingFields> pending_fields_;
  std::unordered_map<FrameTokenKey, std::string, FrameTokenKeyHash> pending_fields_tokens_;
  std::map<std::string, CefRefPtr<CefV8Context>> context_created_;
  // Committed HTML security origin (`window.origin`) captured per frame in OnContextCreated / SetUpKeptWindowDocument
  // before any page script executes (empty for opaque sandboxed documents and non-http(s) origins).
  struct ContextOrigin {
    CefRefPtr<CefV8Context> context;
    std::string origin;
  };
  std::map<std::string, ContextOrigin> context_security_origins_;
  // Per main frame, the main world made for its initial empty document, until the frame's next commit
  // (OnContextCreated, SetUpKeptWindowDocument): its context and the bridge its `window.dew` calls.
  struct InitialEmptyWindow {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<Bridge> bridge;
  };
  std::map<std::string, InitialEmptyWindow> initial_empty_;
  std::set<std::string> eager_fields_on_context_created_;
  std::set<std::string> media_arming_in_progress_;
  std::map<std::string, CefRefPtr<CefV8Context>> armed_subframe_fields_;
  std::set<std::string> arming_subframe_fields_;
  struct EmptySubframeFields {
    CefRefPtr<CefV8Context> context;
    int version = -1;
  };
  std::map<std::string, EmptySubframeFields> no_field_scripts_;
  std::unordered_map<FrameTokenKey, std::string, FrameTokenKeyHash> no_field_scripts_tokens_;
  std::set<std::string> loading_subframes_;
  size_t subframe_cache_prune_at_ = 256;
  struct DeferredSubframeWake {
    int browser_id = -1;
    uint64_t gen = 0;
  };
  std::map<std::string, DeferredSubframeWake> deferred_subframe_wakes_;  // frame_key → (browser_id, generation)
  std::unordered_map<FrameTokenKey, std::string, FrameTokenKeyHash> deferred_wake_tokens_;
  std::map<std::string, NativeFieldSetters> native_field_setters_;
  std::map<std::string, FieldsHooks> fields_hooks_;
  std::unordered_map<std::string, std::vector<std::shared_ptr<PendingSubmitReply>>> pending_submit_replies_;
  std::unordered_map<FrameTokenKey, std::string, FrameTokenKeyHash> fields_hooks_tokens_;
  std::unordered_set<FrameTokenKey, FrameTokenKeyHash> active_form_resets_;
  std::unordered_set<FrameTokenKey, FrameTokenKeyHash> pending_nested_resets_;
  std::unordered_set<FrameTokenKey, FrameTokenKeyHash> installing_fields_;
  std::unordered_set<FrameTokenKey, FrameTokenKeyHash> intervening_install_resets_;
  std::unordered_map<FrameTokenKey, uint64_t, FrameTokenKeyHash> deferred_form_reset_gen_;
  uint64_t next_form_reset_task_gen_ = 0;
  uint64_t next_deferred_wake_gen_ = 0;
  int arm_ancestors_req_id_ = 0;
  struct FrameEntry {
    int browser_id = -1;
    std::string frame_id;
  };
  std::unordered_map<FrameTokenKey, FrameEntry, FrameTokenKeyHash> token_to_frame_;
  size_t token_cache_prune_at_ = 512;
  std::map<int, std::vector<CefRefPtr<CefBrowser>>> live_browsers_;
  std::map<std::string, MainContent> content_;
  std::map<int, std::string> main_frames_;  // browser id → its main frame here
  std::map<int, int> browser_objects_;      // browser id → its live browser objects here (data goes with the last)
  std::map<std::string, int> focus_;  // per frame: 1 editable, 2 media (`OnFocusedNodeChanged`)
  // Patch 0026's signal in this renderer: -1 never set (off in the engine), 0 off, 1 on, or kSignalUnknownVersion.
  static constexpr int kSignalUnknownVersion = -2;
  int native_form_signal_ = -1;
  // The engine took 0026 v2 / 0040 v3 / 0051 v4's switch: the report adds its counters.
  bool form_signal_v2_ = false;
  bool form_signal_v3_ = false;
  bool form_signal_v4_ = false;
  IMPLEMENT_REFCOUNTING(HelperApp);
};

}  // namespace

CefRefPtr<CefApp> CreateHelperApp() {
  return new HelperApp();
}

}  // namespace dew
