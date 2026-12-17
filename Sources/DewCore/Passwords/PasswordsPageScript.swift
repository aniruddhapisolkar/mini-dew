import CoreGraphics
import Foundation

/// The login-form content script and its message
/// protocol. Injected at document start in every frame; posts `window.dew.postMessage("dew.passwords", json)`:
///
/// | type | when | fields |
/// |---|---|---|
/// | `fields` | a login field was found (title-bar key button) | `hasPassword` |
/// | `focus` | a username, current-password or one-time-code field is focused / emptied / the page scrolled / the field moved while the list shows | `field` (`username`, `password`, `code`), `rect` (CSS px, frame viewport), `dpr`, `empty`, `typed` |
/// | `hide` / `blur` | the field got text / lost focus | |
/// | `key` | ↑ ↓ ⏎ ⎋ in the field while the suggestions show | `key` |
/// | `submit` | a form with a password was submitted / the page is left / the form disappeared (a sign-up or change-password form's new password) | `username`, `password` |
/// | `username` | a username-only step was submitted (two-step logins) | `username` |
/// | `offset` | (top frame) position of a sub-frame's field in the page | `x`, `y` |
///
/// Every message carries the frame's random `token`. The app delivers answers directly to the reporting frame over
/// private renderer IPC (matching its exact frame identifier, origin, and token only — never relayed via `postMessage`
/// to sibling frames). No DOM is added to pages (suggestions are a Dew popover).
///
/// Which field is the username and which password is current, new or a confirmation comes from the shared
/// `FieldDetector` (this script's prelude): suggestions show on a username (also alone, on a two-step login's first
/// step) and a current password, never on a new or confirm password, a name, a newsletter box or a card's security code.
public enum PasswordsPageScript {
  public static let messageName = "dew.passwords"
  public static let scriptName = "dew-passwords"

  public static var userScript: UserScript { userScript(fieldsClick: FieldsClick.current) }

  /// The script as `DEW_FIELDS_CLICK` (`FieldsClick`) builds it; `always` is `loginSource` itself.
  public static func userScript(fieldsClick: FieldsClick) -> UserScript {
    UserScript(name: scriptName, source: FieldsClick.loginSource(fieldsClick, loginSource), injectionTime: .documentStart, allFrames: true,
               prelude: FieldDetector.prelude)
  }

  /// The shared field detector, then the login script that uses it, as one script (`userScript` carries the detector
  /// as its prelude instead, which a frame running the address / card script too evaluates once for both).
  public static let source: String = userScript.fullSource

  /// JSON payload delivered privately to the target frame by the engine (`DEW_MSG_PASSWORD_DISPATCH`).
  public static func dispatchJSON(_ payload: DispatchPayload) -> String {
    (try? String(data: JSONEncoder().encode(payload), encoding: .utf8)) ?? "{}"
  }

  /// Confirmed zero-write reply returned when password dispatch is rejected before invoking the page script.
  public static let notDispatchedJSON = #"{"user":false,"pass":false,"submitted":false,"notDispatched":true}"#

  /// JS evaluated in a frame to deliver `payload` (used by unit / WKWebView DOM tests without CEF frame IPC).
  public static func dispatchScript(_ payload: DispatchPayload) -> String {
    "window.__dewPasswords && window.__dewPasswords.dispatch(\(dispatchJSON(payload)));"
  }

  /// JS evaluated in the main frame to read its current document-stream nonce before an unreported-form Dew Agent fill.
  public static let agentStreamScript = "window.__dewPasswords && window.__dewPasswords.agentStream && window.__dewPasswords.agentStream();"

  public struct DispatchPayload: Encodable, Equatable, Sendable {
    public enum Action: String, Encodable, Sendable { case fill, list }
    public var action: Action
    public var targetOrigin: String
    /// Fills only: the main-frame origin the app validated; the page's dispatcher refuses a fill when the top document
    /// has changed origin since (navigation during the Touch ID prompt).
    public var pageOrigin: String?
    public var token: String
    /// Unreported top-frame Dew Agent fills only: current document-stream nonce validated by the page script so a same-origin
    /// `document.open()` rewrite between native check and renderer delivery cannot accept the fill.
    public var streamToken: String?
    public var username: String?
    public var password: String?
    public var showing: Bool?
    public var highlighted: Bool?
    /// List replies only: echoes the page script's monotonic list request sequence so stale hide/show replies are ignored.
    public var seq: Int?
    /// Dew Agent's sign-in (`PasswordsController.agentFill`): the form is sent after the fill, and a first step with only a
    /// username (no field reported yet: `token` "", bound by `streamToken`) is found and filled too.
    public var agent: Bool?
    /// A one-time code (the login's current authenticator code): the person's pick on a code field, or, for Dew Agent, the
    /// code step of its sign-in (or a code box in the sign-in form itself) when the page doesn't ask for a texted or
    /// emailed code.
    public var code: String?
    /// Dew Agent's sign-in whose Allow covers only its code step now (the password went in): a username or password form is
    /// left alone and answered `needsAllow`.
    public var codeOnly: Bool?
    /// Private page-script input identifier captured on focus (before Touch ID) so a focus-based fill cannot land on a
    /// different form or field inside the same frame.
    public var expectedFieldId: Int?
    /// True when the fill was chosen from a focused field (requiring that exact field to remain the live activeElement
    /// before writing); false for an explicit title-bar fill targeting the frame's reported login form.
    public var fromFocus: Bool?

    public static func fill(origin: String, pageOrigin: String, token: String, username: String, password: String,
                            expectedFieldId: Int? = nil, fromFocus: Bool? = nil) -> Self {
      Self(action: .fill, targetOrigin: origin, pageOrigin: pageOrigin, token: token, username: username, password: password,
           expectedFieldId: expectedFieldId, fromFocus: fromFocus)
    }

    public static func fillCode(origin: String, pageOrigin: String, token: String, code: String,
                                expectedFieldId: Int? = nil, fromFocus: Bool? = true) -> Self {
      Self(action: .fill, targetOrigin: origin, pageOrigin: pageOrigin, token: token, code: code,
           expectedFieldId: expectedFieldId, fromFocus: fromFocus)
    }

    /// Dew Agent's fill: `username` and `password` nil when its Allow covers only the code step (`codeOnly`); `code` when the
    /// login has a one-time code.
    public static func agentFill(origin: String, pageOrigin: String, token: String, streamToken: String? = nil,
                                 username: String?, password: String?, code: String? = nil) -> Self {
      Self(action: .fill, targetOrigin: origin, pageOrigin: pageOrigin, token: token, streamToken: streamToken,
           username: username, password: password, agent: true, code: code,
           codeOnly: password == nil && username == nil ? true : nil)
    }

    public static func list(origin: String, token: String, showing: Bool, highlighted: Bool, seq: Int? = nil) -> Self {
      Self(action: .list, targetOrigin: origin, token: token, showing: showing, highlighted: highlighted, seq: seq)
    }
  }

  // swiftlint:disable line_length
  static let loginSource = #"""
(function () {
  'use strict';
  if (window.__dewPasswords) return;
  var bridge = window.dew;
  if (!bridge || typeof bridge.postMessage !== 'function') return;
  var NAME = 'dew.passwords';
  // The engine may also run this script in extensions' isolated worlds (same DOM, own globals). Only the page's main
  // world can be reached by fills, so other worlds stay silent; their extension bindings exist by the first event.
  var otherWorld = null;
  function inOtherWorld() {
    if (otherWorld === null) {
      try { otherWorld = !!(window.chrome && chrome.runtime && chrome.runtime.id); } catch (e) { otherWorld = false; }
    }
    return otherWorld;
  }
  var stringify = JSON.stringify;
  var uncall = Function.prototype.bind.bind(Function.prototype.call);
  var hasOwn = uncall(Object.prototype.hasOwnProperty);
  function own(o, k) { return o && hasOwn(o, k) ? o[k] : undefined; }
  // Private native functions supplied by the renderer before line 1 executes (lexical args; never on window or any object).
  // Falls back to window.dew.postMessage + document_start captures only in WKWebView unit tests without the helper.
  var nativeRand = (typeof __dewNativeRand === 'function') ? __dewNativeRand : null;
  var nativePost = (typeof __dewNativePost === 'function') ? __dewNativePost : null;
  var nativeSet = (typeof __dewNativeSet === 'function') ? __dewNativeSet : null;
  var nativeFocus = (typeof __dewNativeFocus === 'function') ? __dewNativeFocus : null;
  var nativeVisibility = (typeof __dewNativeVisibility === 'function') ? __dewNativeVisibility : null;
  var nativeForm = (typeof __dewNativeForm === 'function') ? __dewNativeForm : null;
  var post = function (body, useRetiring) {
    if (inOtherWorld()) return;
    if (!body || (body.type !== 'offset' && !body.token)) return;
    try {
      if (nativePost) nativePost(body, !!useRetiring);
      else bridge.postMessage(NAME, stringify(body));
    } catch (e) {}
  };
  var HEX = '0123456789abcdef';
  var NativeUint8Array = window.Uint8Array, nativeCrypto = window.crypto;
  var getRandomBytes = nativeCrypto && nativeCrypto.getRandomValues && uncall(nativeCrypto.getRandomValues);
  function makeToken() {
    var bytes = new NativeUint8Array(12);
    if (getRandomBytes) getRandomBytes(nativeCrypto, bytes);
    else crypto.getRandomValues(bytes);
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      var b = bytes[i];
      out += HEX[b >> 4] + HEX[b & 15];
    }
    return out;
  }
  function safeToken() {
    if (typeof nativeRand === 'function') {
      try {
        var r = nativeRand();
        if (typeof r === 'string' && /^[a-f0-9]{16,64}$/.test(r)) return r;
      } catch (e2) {}
    }
    try { return makeToken(); } catch (e) {}
    return '';
  }
  var token = safeToken();
  var agentStream = safeToken();
  var isTop = window.top === window;
  // Use the document's HTML security origin: opaque sandboxed frames have window.origin === 'null' and are rejected.
  var ORIGIN = (typeof window.origin === 'string' && window.origin !== 'null') ? window.origin : '';
  if (!ORIGIN) return;
  var ancestors = location.ancestorOrigins;
  function topOrigin() {
    if (isTop) return ORIGIN;
    var a = ancestors && ancestors.length ? ancestors[ancestors.length - 1] : null;
    if (a && a !== 'null') return a;
    try {
      var topO = window.top.origin;
      return typeof topO === 'string' && topO !== 'null' ? topO : null;
    } catch (e) { return null; }
  }
  var setInputVal = null;
  if (!nativeSet) {
    try {
      var valueSetterDesc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
      setInputVal = valueSetterDesc && valueSetterDesc.set ? uncall(valueSetterDesc.set) : null;
    } catch (e) {}
  }
  var matchesNative = Element.prototype.matches && uncall(Element.prototype.matches);
  // What each field is for comes from the shared detector (FieldDetector, run before this script as its prelude).
  var fields = window.__dewFields;
  if (!fields) return;
  // Only for the username-only step's fallback (a submitted form with no field the detector calls a username).
  var USER = 'input[autocomplete~="username" i],input[autocomplete~="email" i],input[name="username" i],input[name="email" i],input[name="login" i],input[name="user" i],input[id="username" i],input[id="email" i],input[id="login" i],input[type="email"]';
  var TEXT_TYPES = { '': 1, text: 1, email: 1, tel: 1 };
  var SKIP_TYPES = { hidden: 1, submit: 1, button: 1, image: 1, reset: 1, checkbox: 1, radio: 1, file: 1, range: 1, color: 1,
                     date: 1, 'datetime-local': 1, time: 1, week: 1 };
  // Non-text inputs that never flip into a password box (keep `hidden` watched for K1 hidden -> password transitions).
  var TYPE_WATCH_SKIP = { checkbox: 1, radio: 1, button: 1, submit: 1, reset: 1, image: 1, file: 1, range: 1, color: 1 };
  var CODE_TYPES = { '': 1, text: 1, tel: 1, number: 1 };
  var watchedUser = null, watchedPass = null, watchedNew = null, watchedCode = null, announced = false;
  var listShowing = false, highlighted = false, lastPosted = null;
  // Patch 0026's native path (FieldDetector): the engine wakes the shared watch, which then observes the page only while
  // this script is eager. `watchHandle` is the watch's { wake() }.
  var NATIVE = fields.native === true, watchHandle = null;
  var TypeObserver = window.MutationObserver;
  var observeType = TypeObserver && uncall(TypeObserver.prototype.observe);
  var disconnectType = TypeObserver && uncall(TypeObserver.prototype.disconnect);
  var takeRecordsType = TypeObserver && uncall(TypeObserver.prototype.takeRecords);
  var attrOf = Element.prototype.getAttribute && uncall(Element.prototype.getAttribute);
  var hasAttrOf = Element.prototype.hasAttribute && uncall(Element.prototype.hasAttribute);
  var docHasFocus = window.Document && uncall(Document.prototype.hasFocus);
  function nativeGetter(proto, prop) {
    try {
      var d = proto && Object.getOwnPropertyDescriptor(proto, prop);
      return d && typeof d.get === 'function' ? uncall(d.get) : null;
    } catch (e) { return null; }
  }
  var docActiveOf = nativeGetter(window.Document && Document.prototype, 'activeElement') ||
    nativeGetter(window.HTMLDocument && HTMLDocument.prototype, 'activeElement');
  var elShadowRootOf = nativeGetter(window.Element && Element.prototype, 'shadowRoot');
  var shadowActiveOf = nativeGetter(window.ShadowRoot && ShadowRoot.prototype, 'activeElement');
  var computedStyleOf = window.getComputedStyle && uncall(window.getComputedStyle);
  var cssPropOf = window.CSSStyleDeclaration && CSSStyleDeclaration.prototype.getPropertyValue &&
    uncall(CSSStyleDeclaration.prototype.getPropertyValue);
  function hasItem(list, target) {
    if (!list) return false;
    for (var i = 0; i < list.length; i++) if (list[i] === target) return true;
    return false;
  }
  var elTagNameOf = nativeGetter(window.Element && Element.prototype, 'tagName');
  var elClosestOf = window.Element && Element.prototype.closest && uncall(Element.prototype.closest);
  var nodeRootOf = window.Node && Node.prototype.getRootNode && uncall(Node.prototype.getRootNode);
  var nodeTypeOf = nativeGetter(window.Node && Node.prototype, 'nodeType');
  var docQuerySel = window.Document && Document.prototype.querySelector && uncall(Document.prototype.querySelector);
  var docQueryAll = window.Document && Document.prototype.querySelectorAll && uncall(Document.prototype.querySelectorAll);
  var fragQueryAll = window.DocumentFragment && DocumentFragment.prototype.querySelectorAll && uncall(DocumentFragment.prototype.querySelectorAll);
  var elQueryAll = window.Element && Element.prototype.querySelectorAll && uncall(Element.prototype.querySelectorAll);
  var nodeListLenOf = nativeGetter(window.NodeList && NodeList.prototype, 'length');
  var htmlClick = window.HTMLElement && HTMLElement.prototype.click && uncall(HTMLElement.prototype.click);
  var inpFormOf = nativeGetter(window.HTMLInputElement && HTMLInputElement.prototype, 'form');
  var btnFormOf = nativeGetter(window.HTMLButtonElement && HTMLButtonElement.prototype, 'form');
  var selFormOf = nativeGetter(window.HTMLSelectElement && HTMLSelectElement.prototype, 'form');
  var taFormOf = nativeGetter(window.HTMLTextAreaElement && HTMLTextAreaElement.prototype, 'form');
  var inpTypeOf = nativeGetter(window.HTMLInputElement && HTMLInputElement.prototype, 'type');
  var btnTypeOf = nativeGetter(window.HTMLButtonElement && HTMLButtonElement.prototype, 'type');
  var formActionOf = nativeGetter(window.HTMLFormElement && HTMLFormElement.prototype, 'action');
  var formMethodOf = nativeGetter(window.HTMLFormElement && HTMLFormElement.prototype, 'method');
  var formTargetOf = nativeGetter(window.HTMLFormElement && HTMLFormElement.prototype, 'target');
  var formEnctypeOf = nativeGetter(window.HTMLFormElement && HTMLFormElement.prototype, 'enctype');
  var btnFormActionOf = nativeGetter(window.HTMLButtonElement && HTMLButtonElement.prototype, 'formAction');
  var btnFormMethodOf = nativeGetter(window.HTMLButtonElement && HTMLButtonElement.prototype, 'formMethod');
  var btnFormTargetOf = nativeGetter(window.HTMLButtonElement && HTMLButtonElement.prototype, 'formTarget');
  var btnFormEnctypeOf = nativeGetter(window.HTMLButtonElement && HTMLButtonElement.prototype, 'formEnctype');
  var inpFormActionOf = nativeGetter(window.HTMLInputElement && HTMLInputElement.prototype, 'formAction');
  var inpFormMethodOf = nativeGetter(window.HTMLInputElement && HTMLInputElement.prototype, 'formMethod');
  var inpFormTargetOf = nativeGetter(window.HTMLInputElement && HTMLInputElement.prototype, 'formTarget');
  var inpFormEnctypeOf = nativeGetter(window.HTMLInputElement && HTMLInputElement.prototype, 'formEnctype');
  // K1's record of which boxes it observes, this script's own (a box moved in from another frame keeps no mark from it).
  var TypeSeen = window.WeakMap, typeSeen = TypeSeen && new TypeSeen();
  var mapHas = TypeSeen && uncall(TypeSeen.prototype.has);
  var seenRound = TypeSeen && uncall(TypeSeen.prototype.get), markSeen = TypeSeen && uncall(TypeSeen.prototype.set);
  var mapDelete = TypeSeen && uncall(TypeSeen.prototype.delete);
  // Private per-(element, form, role) bindings (never stored on DOM elements): moving an input to another form,
  // changing its role, or detaching it retires the binding so refocusing allocates a fresh monotonic fieldId.
  var fieldBindings = TypeSeen ? new TypeSeen() : null, nextFieldId = 1;
  var fbEls = [], fbMeta = [];
  function lookupBinding(el) {
    if (!el) return null;
    if (fieldBindings && seenRound) {
      try { return seenRound(fieldBindings, el) || null; } catch (e) {}
    }
    for (var i = 0; i < fbEls.length; i++) if (fbEls[i] === el) return fbMeta[i];
    return null;
  }
  function retireBinding(el) {
    if (!el) return;
    if (fieldBindings && mapDelete) {
      try { mapDelete(fieldBindings, el); } catch (e) {}
    }
    for (var i = 0; i < fbEls.length; i++) {
      if (fbEls[i] === el) {
        fbEls.splice(i, 1);
        fbMeta.splice(i, 1);
        break;
      }
    }
  }
  function storeBinding(el, meta) {
    if (fieldBindings && markSeen) {
      try { markSeen(fieldBindings, el, meta); return; } catch (e) {}
    }
    for (var i = 0; i < fbEls.length; i++) {
      if (fbEls[i] === el) { fbMeta[i] = meta; return; }
    }
    if (fbEls.length >= 512) {
      var keepE = [], keepM = [];
      for (var j = 0; j < fbEls.length; j++) {
        if (fbEls[j] && fbEls[j].isConnected) { keepE[keepE.length] = fbEls[j]; keepM[keepM.length] = fbMeta[j]; }
      }
      if (keepE.length >= 512) {
        for (var s = 1; s < keepE.length; s++) { keepE[s - 1] = keepE[s]; keepM[s - 1] = keepM[s]; }
        keepE.length = 511; keepM.length = 511;
      }
      fbEls = keepE; fbMeta = keepM;
    }
    fbEls[fbEls.length] = el;
    fbMeta[fbMeta.length] = meta;
  }
  function fieldIdOf(el) {
    var b = lookupBinding(el);
    return b ? b.id : 0;
  }
  function fieldIdFor(el, form, role, pairedPass, pairedPassType) {
    if (!el) return 0;
    var pEl = pairedPass || null;
    var pType = pEl ? (pairedPassType || null) : null;
    var prev = lookupBinding(el);
    if (prev && prev.form === form && prev.role === role &&
        prev.pairedPass === pEl && prev.pairedPassType === pType && !prev.pairedDetached) {
      return prev.id;
    }
    var id = nextFieldId++;
    storeBinding(el, { id: id, form: form, role: role, pairedPass: pEl, pairedPassType: pType, pairedDetached: false });
    return id;
  }
  var setTimer = uncall(window.setTimeout), clearTimer = uncall(window.clearTimeout);
  var streamGen = 0, focusSent = false, focusSeq = 0, listSeq = 0, lastFocusGen = -1, lastFocusEl = null, streamPosted = false;
  var selectionGen = 0, lastSelectedEl = null, lastSelectedForm = null, internalFocusEl = null;
  var activeCodeBoxes = null, activeCodeForm = null, activeFillPass = null, activeFillForm = null, activeFillPassType = null, activeManualFill = false;
  var focusedMeta = null, reportedMeta = null;
  function isApprovedManualFocusTarget(el) {
    if (!el || el.nodeType !== 1) return false;
    if (el === internalFocusEl) return true;
    if (!el.isConnected || el.ownerDocument !== document) return false;
    if (activeFillPass && el === activeFillPass && formOf(el) === activeFillForm) {
      return isValidLoginPass(el) && (activeFillPassType !== 'current-password' || typeOf(el) === 'current-password');
    }
    if (activeCodeBoxes && hasItem(activeCodeBoxes, el) && formOf(el) === activeCodeForm) {
      return isValidCodeBox(el, activeCodeForm, activeCodeBoxes.length > 1);
    }
    return false;
  }
  function noteSelection(el, form) {
    if (el && isApprovedManualFocusTarget(el)) return;
    if (el !== lastSelectedEl || form !== lastSelectedForm) {
      selectionGen++;
      lastSelectedEl = el || null;
      lastSelectedForm = form || null;
    }
  }
  function shadowContains(ancestor, target) {
    if (!ancestor || !target) return false;
    var cur = target;
    while (cur) {
      if (ancestor === cur || (ancestor.nodeType === 1 && ancestor.contains && ancestor.contains(cur))) return true;
      var root = cur.getRootNode ? cur.getRootNode() : null;
      if (!root || root === document || root.nodeType !== 11 || !root.host) break;
      cur = root.host;
    }
    return false;
  }
  function wasRemovedInRecords(records, target) {
    if (!records || !target || typeof records.length !== 'number' || typeof records === 'string') return false;
    for (var i = 0; i < records.length; i++) {
      var rem = records[i] && records[i].removedNodes;
      if (!rem || !rem.length) continue;
      for (var j = 0; j < rem.length; j++) {
        if (shadowContains(rem[j], target)) return true;
      }
    }
    return false;
  }
  function drainMutations() {
    if (watchHandle && watchHandle.flush) watchHandle.flush();
    if (!takeRecordsType || !activeShadowObs.length) return;
    var snap = { __proto__: null, length: 0 };
    for (var si = 0; si < activeShadowObs.length; si++) snap[snap.length++] = activeShadowObs[si];
    for (var i = 0; i < snap.length; i++) {
      var sMo = snap[i] && snap[i].mo;
      if (!sMo) continue;
      var recs = null;
      try { recs = takeRecordsType(sMo); } catch (e) { recs = null; }
      if (recs && recs.length) changed(recs);
    }
  }
  var submitTimer = null, activeSubmitCancel = null;
  function cancelPendingSubmit() {
    if (submitTimer !== null) { clearTimer(window, submitTimer); submitTimer = null; }
    var fn = activeSubmitCancel;
    activeSubmitCancel = null;
    if (typeof fn === 'function') { try { fn(); } catch (e) {} }
  }
  var NativeWeakSet = window.WeakSet, watchedInputs = NativeWeakSet ? new NativeWeakSet() : null;
  var codeInputs = NativeWeakSet ? new NativeWeakSet() : null;
  var wsHas = NativeWeakSet && uncall(NativeWeakSet.prototype.has);
  var wsAdd = NativeWeakSet && uncall(NativeWeakSet.prototype.add);
  var wsDelete = NativeWeakSet && uncall(NativeWeakSet.prototype.delete);
  var addTargetListener = window.EventTarget && uncall(window.EventTarget.prototype.addEventListener);
  var removeTargetListener = window.EventTarget && uncall(window.EventTarget.prototype.removeEventListener);
  var dispatchEv = window.EventTarget && uncall(window.EventTarget.prototype.dispatchEvent);
  var NativeEvent = window.Event;
  function addEvent(target, type, fn, opts) {
    if (addTargetListener) { try { addTargetListener(target, type, fn, opts); return; } catch (e) {} }
    target.addEventListener(type, fn, opts);
  }
  function removeEvent(target, type, fn, opts) {
    if (removeTargetListener) { try { removeTargetListener(target, type, fn, opts); return; } catch (e) {} }
    target.removeEventListener(type, fn, opts);
  }
  // Private document-stream canary: Document::open() erases all document listeners even without patch 0058, so
  // dispatching this private non-bubbling event detects same-origin document rewrites on release engines too.
  var canaryName = '', canaryHit = false, streamDocEl = null;
  function onCanary() { canaryHit = true; }
  function armCanary() {
    if (canaryName) { try { removeEvent(document, canaryName, onCanary, true); } catch (e) {} }
    var r = safeToken();
    canaryName = r ? ('__dew_c_' + r) : '';
    if (canaryName) {
      try { addEvent(document, canaryName, onCanary, true); } catch (e) { canaryName = ''; }
    }
    streamDocEl = document.documentElement || null;
  }
  function canaryIntact() {
    if (!canaryName || !NativeEvent || !dispatchEv) return false;
    canaryHit = false;
    try { dispatchEv(document, new NativeEvent(canaryName)); } catch (e) { return false; }
    if (!canaryHit) return false;
    if (streamDocEl && document.documentElement !== streamDocEl) return false;
    return true;
  }
  function deepFocusFrom(el) {
    if (!el) return null;
    if (nativeFocus) {
      try { return nativeFocus(el) || null; } catch (e) { return null; }
    }
    var cur = el, hops = 0;
    while (cur && hops < 64) {
      hops++;
      var sr = null;
      if (elShadowRootOf) { try { sr = elShadowRootOf(cur); } catch (e) { sr = null; } }
      if (!sr) break;
      var next = null;
      if (shadowActiveOf) { try { next = shadowActiveOf(sr); } catch (e) { next = null; } }
      if (!next || next === cur) break;
      cur = next;
    }
    return cur;
  }
  function deepActiveElement() {
    if (nativeFocus) {
      try { return nativeFocus() || null; } catch (e) { return null; }
    }
    var el = null;
    if (docActiveOf) { try { el = docActiveOf(document); } catch (e) { el = null; } }
    return deepFocusFrom(el);
  }
  var lastFocusEvent = null, lastPointerEvent = null;
  function eventTarget(e) {
    if (e && e.type === 'focusin') lastFocusEvent = e;
    else if (e && e.type === 'pointerdown') lastPointerEvent = e;
    var t = e && e.target;
    return t && t.shadowRoot && e.composedPath ? (e.composedPath()[0] || t) : t;
  }
  var watchedRoots = NativeWeakSet ? new NativeWeakSet() : null, watchedRootList = [];
  // Active login/code shadow-root observers are tracked independently of the 64-root passive listener cap so an active
  // field's shadow root is always observed for removals/redraws even on pages with >64 connected shadow roots.
  var activeShadowObs = [];
  function isOwnShadowRoot(r) {
    return !!(r && r.nodeType === 11 && r.ownerDocument === document &&
              r.host && r.host.isConnected && r.host.ownerDocument === document);
  }
  function onShadowFocusIn(e) {
    if (e === lastFocusEvent) return;
    var r = e && e.currentTarget;
    if (r && r.nodeType === 11 && !isOwnShadowRoot(r)) {
      removeEvent(r, 'focusin', onShadowFocusIn, true);
      removeEvent(r, 'pointerdown', onShadowPointerDown, true);
      if (watchedRoots && wsDelete) wsDelete(watchedRoots, r);
      return;
    }
    onDocFocusIn(e);
  }
  function onShadowPointerDown(e) {
    if (e === lastPointerEvent) return;
    var r = e && e.currentTarget;
    if (r && r.nodeType === 11 && !isOwnShadowRoot(r)) {
      removeEvent(r, 'focusin', onShadowFocusIn, true);
      removeEvent(r, 'pointerdown', onShadowPointerDown, true);
      if (watchedRoots && wsDelete) wsDelete(watchedRoots, r);
      return;
    }
    onDocPointerDown(e);
  }
  function collectShadowRoots(el, out) {
    var cur = el;
    while (cur && cur.getRootNode) {
      var root = cur.getRootNode();
      if (!root || root === document || root.nodeType !== 11 || !root.host ||
          root.ownerDocument !== document || root.host.ownerDocument !== document) break;
      if (root.host.isConnected && !hasItem(out, root)) out[out.length] = root;
      cur = root.host;
    }
  }
  function syncActiveShadowObservers(extraEl) {
    var wanted = [];
    var targets = [watchedPass, watchedNew, watchedUser, watchedCode, focusedMeta && focusedMeta.el, extraEl];
    for (var ti = 0; ti < targets.length; ti++) {
      if (targets[ti] && targets[ti].isConnected && targets[ti].ownerDocument === document) collectShadowRoots(targets[ti], wanted);
    }
    var kept = [];
    for (var i = 0; i < activeShadowObs.length; i++) {
      var item = activeShadowObs[i];
      if (isOwnShadowRoot(item.root) && hasItem(wanted, item.root)) {
        kept[kept.length] = item;
      } else {
        if (item.mo && disconnectType) { try { disconnectType(item.mo); } catch (e) {} }
        item.mo = null;
      }
    }
    for (var wi = 0; wi < wanted.length; wi++) {
      var root = wanted[wi], found = false;
      for (var ki = 0; ki < kept.length; ki++) { if (kept[ki].root === root) { found = true; break; } }
      if (found) continue;
      var sMo = null;
      if (TypeObserver && observeType && disconnectType) {
        try {
          sMo = new TypeObserver(function (records) { changed(records); });
          observeType(sMo, root, { childList: true, subtree: true });
        } catch (e) { sMo = null; }
      }
      if (sMo) kept[kept.length] = { root: root, mo: sMo };
    }
    activeShadowObs = kept;
  }
  var NativeWeakRef = typeof window.WeakRef === 'function' ? window.WeakRef : null;
  var weakDeref = NativeWeakRef && NativeWeakRef.prototype && NativeWeakRef.prototype.deref && uncall(NativeWeakRef.prototype.deref);
  function wrapWeak(obj) { return NativeWeakRef ? new NativeWeakRef(obj) : obj; }
  function unwrapWeak(ref) {
    if (!ref) return null;
    if (NativeWeakRef && weakDeref) { try { return weakDeref(ref) || null; } catch (e) { return null; } }
    return ref;
  }
  function settleShadowObservers() {
    syncActiveShadowObservers();
    if (!watchedRootList.length) return;
    var live = [];
    for (var i = 0; i < watchedRootList.length; i++) {
      var ref = watchedRootList[i], r = unwrapWeak(ref);
      if (!r) continue;
      if (!isOwnShadowRoot(r)) {
        removeEvent(r, 'focusin', onShadowFocusIn, true);
        removeEvent(r, 'pointerdown', onShadowPointerDown, true);
        if (watchedRoots && wsDelete) wsDelete(watchedRoots, r);
        continue;
      }
      live[live.length] = ref;
    }
    watchedRootList = live;
  }
  function watchShadowRoot(el, observeMutations) {
    if (observeMutations) syncActiveShadowObservers(el);
    var cur = el;
    while (cur && cur.getRootNode) {
      var root = cur.getRootNode();
      if (!root || root === document || root.nodeType !== 11 || !root.host ||
          root.ownerDocument !== document || root.host.ownerDocument !== document) break;
      if (watchedRoots && wsHas(watchedRoots, root)) {
        for (var ti = 0; ti < watchedRootList.length; ti++) {
          if (unwrapWeak(watchedRootList[ti]) === root) {
            if (ti + 1 < watchedRootList.length) {
              var kept = watchedRootList[ti];
              for (var tj = ti + 1; tj < watchedRootList.length; tj++) watchedRootList[tj - 1] = watchedRootList[tj];
              watchedRootList[watchedRootList.length - 1] = kept;
            }
            break;
          }
        }
        cur = root.host;
        continue;
      }
      if (watchedRootList.length >= 64) {
        settleShadowObservers();
      }
      if (watchedRootList.length >= 64) {
        var evicted = unwrapWeak(watchedRootList[0]);
        for (var si = 1; si < watchedRootList.length; si++) watchedRootList[si - 1] = watchedRootList[si];
        watchedRootList.length = watchedRootList.length - 1;
        if (evicted) {
          removeEvent(evicted, 'focusin', onShadowFocusIn, true);
          removeEvent(evicted, 'pointerdown', onShadowPointerDown, true);
          if (watchedRoots && wsDelete) wsDelete(watchedRoots, evicted);
        }
      }
      if (watchedRootList.length < 64) {
        watchedRootList[watchedRootList.length] = wrapWeak(root);
        addEvent(root, 'focusin', onShadowFocusIn, true);
        addEvent(root, 'pointerdown', onShadowPointerDown, true);
        if (watchedRoots) wsAdd(watchedRoots, root);
      }
      cur = root.host;
    }
  }
  function clearWatchedRoots() {
    for (var i = 0; i < watchedRootList.length; i++) {
      var r = unwrapWeak(watchedRootList[i]);
      if (!r) continue;
      removeEvent(r, 'focusin', onShadowFocusIn, true);
      removeEvent(r, 'pointerdown', onShadowPointerDown, true);
    }
    for (var ai = 0; ai < activeShadowObs.length; ai++) {
      if (activeShadowObs[ai].mo && disconnectType) { try { disconnectType(activeShadowObs[ai].mo); } catch (e) {} }
    }
    watchedRootList = [];
    activeShadowObs = [];
    if (NativeWeakSet) watchedRoots = new NativeWeakSet();
  }

  function visible(el) {
    if (!el || el.isConnected === false) return false;
    if (!(el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0)) return false;
    if (nativeVisibility) {
      try {
        var nv = nativeVisibility(el);
        if (nv === 'hidden' || nv === 'collapse') return false;
      } catch (e) {}
    } else if (computedStyleOf) {
      try {
        var cs = computedStyleOf(window, el);
        var vis = cs ? (cssPropOf ? cssPropOf(cs, 'visibility') : cs.visibility) : '';
        if (vis === 'hidden' || vis === 'collapse') return false;
      } catch (e) {}
    }
    return true;
  }
  function isDisabled(el) {
    if (!el) return true;
    if (el.disabled) return true;
    if (matchesNative) {
      try { if (matchesNative(el, ':disabled')) return true; } catch (e) {}
    } else if (el.matches) {
      try { if (el.matches(':disabled')) return true; } catch (e) {}
    }
    var cur = el.parentElement;
    while (cur) {
      if (cur.tagName === 'FIELDSET' && cur.disabled) {
        var firstLegend = null;
        for (var ch = cur.firstElementChild; ch; ch = ch.nextElementSibling) {
          if (ch.tagName === 'LEGEND') { firstLegend = ch; break; }
        }
        if (!firstLegend || !firstLegend.contains(el)) return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }
  function isPass(el) { return el && el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password'; }
  function isText(el) { return el && el.tagName === 'INPUT' && TEXT_TYPES[(el.type || '').toLowerCase()] === 1; }
  function ofType(list, type, needValue) {
    var hidden = null;
    for (var i = 0; i < list.length; i++) {
      var el = list[i].element;
      if (list[i].type !== type || (needValue && !el.value)) continue;
      if (visible(el)) return el;
      hidden = hidden || el;
    }
    return type === 'username' ? hidden : null;
  }
  function typeOf(el) { var info = fields.field(el); return info ? info.type : null; }
  // A field's login role: suggestions show on usernames and current passwords, but not on a sign-up form's username
  // (a new password and no current one); new / confirm passwords are only watched, so their value is saved when the
  // form is sent.
  function classify(el) {
    if (!el || el.tagName !== 'INPUT' || isDisabled(el) || el.readOnly) return null;
    if (SKIP_TYPES[String((attrOf ? attrOf(el, 'type') : el.getAttribute('type')) || '').toLowerCase()] === 1) return null;
    if (!visible(el)) return null;
    var list = fields.formFields(el), type = null;
    for (var i = 0; i < list.length; i++) if (list[i].element === el) type = list[i].type;
    var user = ofType(list, 'username');
    if (user && !visible(user)) user = null;
    if (type === 'current-password') return { user: user, pass: el, field: 'password', list: true };
    if (type === 'username') {
      var current = ofType(list, 'current-password'), fresh = ofType(list, 'new-password');
      return { user: el, pass: current, fresh: fresh, field: 'username', list: !(fresh && !current) };
    }
    if (type === 'new-password' || type === 'confirm-password') {
      return { user: user, pass: null, fresh: type === 'new-password' ? el : ofType(list, 'new-password'), field: 'password', list: false };
    }
    return null;
  }
  function rectOf(el) {
    var r = el.getBoundingClientRect();
    return { __proto__: null, x: r.left, y: r.top, width: r.width, height: r.height };
  }
  // True when `el` is a 1-character digit box immediately preceded by another valid digit box or digit subgroup
  // (mirroring `codeBoxes`'s leading-box check so continuation boxes never open a picker that `codeBoxes` rejects).
  function isContinuationCodeBox(el) {
    if (!el || el.tagName !== 'INPUT' || el.maxLength !== 1) return false;
    var ownerForm = formOf(el);
    if (ownerForm && (!ownerForm.contains || !ownerForm.contains(el))) return false;
    var rootNode = (el.getRootNode && el.getRootNode()) || document;
    var stopNode = ownerForm || (rootNode === document ? document.body : rootNode) || document.documentElement;
    var isDigit = function (b) {
      return !!(b && b.tagName === 'INPUT' && isValidCodeBox(b, ownerForm, true) &&
        (!ownerForm || (ownerForm.contains && ownerForm.contains(b))));
    };
    var visibleControlsIn = function (node) {
      var out = { __proto__: null, length: 0 };
      if (!node || node.nodeType !== 1) return out;
      var tag = node.tagName;
      if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'BUTTON') {
        if (node === el || visible(node)) out[out.length++] = node;
        return out;
      }
      var list = node.querySelectorAll ? node.querySelectorAll('input,select,textarea,button') : [];
      for (var i = 0; i < list.length; i++) {
        if (list[i] === el || visible(list[i])) out[out.length++] = list[i];
      }
      return out;
    };
    var curChild = el;
    for (var depth = 0; depth <= 3; depth++) {
      var parent = curChild.parentElement || curChild.parentNode;
      if (!parent || parent === document || parent === document.documentElement || !parent.children) return false;
      if (ownerForm && parent !== ownerForm && (!ownerForm.contains || !ownerForm.contains(parent))) return false;
      var kids = parent.children;
      var idx = -1;
      for (var ki = 0; ki < kids.length; ki++) {
        if (kids[ki] === curChild) { idx = ki; break; }
      }
      if (idx < 0) return false;
      for (var bi = idx - 1; bi >= 0; bi--) {
        var vc = visibleControlsIn(kids[bi]);
        if (!vc.length) continue;
        if (isDigit(vc[vc.length - 1]) || (depth === 0 && isDigit(vc[0]))) return true;
        return false;
      }
      if (parent === stopNode) return false;
      curChild = parent;
    }
    return false;
  }
  // A one-time-code box (the detector's `one-time-code`: its autocomplete, or a code's label and shape).
  function isCode(el) {
    return !!el && el.tagName === 'INPUT' && CODE_TYPES[(el.type || '').toLowerCase()] === 1 && visible(el) && !isDisabled(el) && !el.readOnly &&
      typeOf(el) === 'one-time-code' && !isContinuationCodeBox(el);
  }
  // The code box to fill: the watched one, else the first in `root` (a form, or the page).
  function findCode(root) {
    if (watchedCode) {
      if (!watchedCode.isConnected || !visible(watchedCode) || !isCode(watchedCode)) watchedCode = null;
      else if (!root || root === document || (root.tagName === 'FORM' ? formOf(watchedCode) === root : root.contains(watchedCode))) return watchedCode;
    }
    var all = (root && root.tagName === 'FORM') ? allFormControls(root) : (root || document).querySelectorAll('input');
    for (var i = 0; i < all.length; i++) if (isCode(all[i])) return all[i];
    return null;
  }
  // A code split over one-character boxes (one per digit): the box and its contiguous sibling boxes or symmetric
  // subgroups (e.g. per-digit wrappers or 3+3 grouped digits with a dash separator) bounded strictly inside `formOf(el)`
  // (never externally associated via `form="..."`), requiring an exact unambiguous run matching `length` starting at `el`.
  // Invalid or ambiguous split groups return an empty list so nothing writes the full code into a single digit cell.
  function codeBoxes(el, length) {
    var single = function () { return { __proto__: null, length: 1, 0: el }; };
    var none = function () { return { __proto__: null, length: 0 }; };
    if (!el || el.maxLength !== 1 || !(length > 1)) return single();
    var ownerForm = formOf(el);
    if (ownerForm && (!ownerForm.contains || !ownerForm.contains(el))) return none();
    var rootNode = (el.getRootNode && el.getRootNode()) || document;
    var stopNode = ownerForm || (rootNode === document ? document.body : rootNode) || document.documentElement;
    var isDigit = function (b) {
      return !!(b && b.tagName === 'INPUT' && isValidCodeBox(b, ownerForm, true) &&
        (!ownerForm || (ownerForm.contains && ownerForm.contains(b))));
    };
    var visibleControlsIn = function (node) {
      var out = { __proto__: null, length: 0 };
      if (!node || node.nodeType !== 1) return out;
      var tag = node.tagName;
      if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'BUTTON') {
        if (node === el || visible(node)) out[out.length++] = node;
        return out;
      }
      var list = node.querySelectorAll ? node.querySelectorAll('input,select,textarea,button') : [];
      for (var i = 0; i < list.length; i++) {
        if (list[i] === el || visible(list[i])) out[out.length++] = list[i];
      }
      return out;
    };
    var curChild = el;
    var prevGroupSize = 1;
    for (var depth = 0; depth <= 3; depth++) {
      var parent = curChild.parentElement || curChild.parentNode;
      if (!parent || parent === document || parent === document.documentElement || !parent.children) return none();
      if (ownerForm && parent !== ownerForm && (!ownerForm.contains || !ownerForm.contains(parent))) return none();
      var kids = parent.children;
      var idx = -1;
      for (var ki = 0; ki < kids.length; ki++) {
        if (kids[ki] === curChild) { idx = ki; break; }
      }
      if (idx < 0) return none();
      var inspectKid = function (kid) {
        if (depth === 0) {
          var tag = kid.tagName;
          if (tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'BUTTON') {
            if (kid !== el && !visible(kid)) return { kind: 'empty', boxes: null };
            return isDigit(kid)
              ? { kind: 'match', boxes: { __proto__: null, length: 1, 0: kid } }
              : { kind: 'other', boxes: null, hasDigit: false };
          }
          var vc0 = visibleControlsIn(kid);
          if (!vc0.length) return { kind: 'empty', boxes: null };
          return { kind: 'other', boxes: null, hasDigit: isDigit(vc0[0]) || isDigit(vc0[vc0.length - 1]) };
        }
        var vc = visibleControlsIn(kid);
        if (!vc.length) return { kind: 'empty', boxes: null };
        var allDigits = true;
        for (var vi = 0; vi < vc.length; vi++) {
          if (!isDigit(vc[vi])) { allDigits = false; break; }
        }
        if (allDigits && vc.length === prevGroupSize) return { kind: 'match', boxes: vc };
        return { kind: 'other', boxes: null, hasDigit: allDigits || isDigit(vc[0]) || isDigit(vc[vc.length - 1]) };
      };
      var selfInfo = inspectKid(curChild);
      if (selfInfo.kind !== 'match') return none();
      // Reject if a valid digit (or matching digit subgroup) immediately precedes `curChild`.
      var hasPriorOther = false;
      for (var bi = idx - 1; bi >= 0; bi--) {
        var prevInfo = inspectKid(kids[bi]);
        if (prevInfo.kind === 'empty') continue;
        if (prevInfo.kind === 'match' || prevInfo.hasDigit) return none();
        hasPriorOther = true;
        break;
      }
      var run = { __proto__: null, length: 0 };
      var hitBlocker = false;
      var nextHasDigit = false;
      for (var fi = idx; fi < kids.length; fi++) {
        var info = (fi === idx) ? selfInfo : inspectKid(kids[fi]);
        if (info.kind === 'empty') continue;
        if (info.kind !== 'match') {
          hitBlocker = true;
          if (info.hasDigit) nextHasDigit = true;
          break;
        }
        for (var mi = 0; mi < info.boxes.length; mi++) {
          run[run.length++] = info.boxes[mi];
          if (run.length > length) return none();
        }
      }
      if (run.length === length) {
        if (nextHasDigit) return none();
        // Check enclosing wrapper levels (within the same depth and owning-form bounds) for immediately adjacent
        // digit boxes/groups (e.g. 4+4 for a 4-digit code, or 6+2 separated by an extra wrapper).
        var curWrap = parent;
        var blockedBefore = hasPriorOther;
        var blockedAfter = hitBlocker;
        for (var up = depth; up <= 3 && curWrap && curWrap !== stopNode && (!blockedBefore || !blockedAfter); up++) {
          var enc = curWrap.parentElement || curWrap.parentNode;
          if (!enc || enc === document || enc === document.documentElement || !enc.children) break;
          if (ownerForm && enc !== ownerForm && (!ownerForm.contains || !ownerForm.contains(enc))) break;
          var encKids = enc.children;
          var pidx = -1;
          for (var ei = 0; ei < encKids.length; ei++) {
            if (encKids[ei] === curWrap) { pidx = ei; break; }
          }
          if (pidx < 0) break;
          if (!blockedBefore) {
            for (var eb = pidx - 1; eb >= 0; eb--) {
              var evb = visibleControlsIn(encKids[eb]);
              if (!evb.length) continue;
              if (isDigit(evb[evb.length - 1])) return none();
              blockedBefore = true;
              break;
            }
          }
          if (!blockedAfter) {
            for (var ef = pidx + 1; ef < encKids.length; ef++) {
              var evf = visibleControlsIn(encKids[ef]);
              if (!evf.length) continue;
              if (isDigit(evf[0])) return none();
              blockedAfter = true;
              break;
            }
          }
          curWrap = enc;
        }
        return run;
      }
      if (hitBlocker || hasPriorOther || parent === stopNode) return none();
      curChild = parent;
      prevGroupSize = run.length;
    }
    return none();
  }
  function setValue(el, value, onWritten) {
    if (nativeSet) {
      if (!nativeSet(el, 0, value)) return false;
    } else if (setInputVal) {
      try { setInputVal(el, value); } catch (e) { return false; }
    } else {
      return false;
    }
    if (typeof onWritten === 'function') onWritten(el);
    // Native write succeeded: notify listeners via captured primitives without letting page throws erase the write.
    try {
      if (dispatchEv && NativeEvent) dispatchEv(el, new NativeEvent('input', { bubbles: true }));
      else el.dispatchEvent(new Event('input', { bubbles: true }));
    } catch (e) {}
    try {
      if (dispatchEv && NativeEvent) dispatchEv(el, new NativeEvent('change', { bubbles: true }));
      else el.dispatchEvent(new Event('change', { bubbles: true }));
    } catch (e) {}
    return true;
  }
  function isValidCodeBox(el, origForm, isSplitRun) {
    if (!el || !el.isConnected || el.ownerDocument !== document || el.tagName !== 'INPUT' ||
        isDisabled(el) || el.readOnly || !visible(el) || formOf(el) !== origForm ||
        CODE_TYPES[(el.type || '').toLowerCase()] !== 1) return false;
    var bt = typeOf(el);
    if (bt && bt !== 'one-time-code') return false;
    if (isSplitRun) return el.maxLength === 1;
    return isCode(el);
  }
  function fillCode(code, el, notExpired, beforeDigit, initialBoxes) {
    var startGen = streamGen, origForm = formOf(el);
    var alive = function () {
      return streamGen === startGen && canaryIntact() &&
        (!streamDocEl || document.documentElement === streamDocEl) &&
        (typeof notExpired !== 'function' || !!notExpired());
    };
    if (!alive()) return { ok: false, wroteAny: false, boxes: null };
    var boxes = (initialBoxes && initialBoxes.length) ? initialBoxes : codeBoxes(el, code.length);
    if (!boxes || !boxes.length || boxes[0] !== el || (boxes.length !== 1 && boxes.length !== code.length)) {
      return { ok: false, wroteAny: false, boxes: null };
    }
    var wrote = false;
    var focusLeft = false;
    var startFocus = deepActiveElement();
    var prevCodeBoxes = activeCodeBoxes, prevCodeForm = activeCodeForm;
    var codeFocusRoot = (el && el.getRootNode) ? el.getRootNode() : document;
    var onCodeLeave = function (e) {
      var dest = e && e.relatedTarget;
      var deepDest = deepFocusFrom(dest);
      if (!deepDest || !isApprovedManualFocusTarget(deepDest)) {
        focusLeft = true;
        if (activeManualFill) selectionGen++;
      }
    };
    activeCodeBoxes = boxes;
    activeCodeForm = origForm;
    if (codeFocusRoot) addEvent(codeFocusRoot, 'focusout', onCodeLeave, true);
    var result = null;
    var markCodeInput = function (box) { if (codeInputs && wsAdd) wsAdd(codeInputs, box); };
    try {
      if (boxes.length === 1) {
        if (codeRunStillValid(el, boxes, origForm, code.length) &&
            (typeof beforeDigit !== 'function' || !!beforeDigit(false)) && alive()) {
          if (!setValue(el, code, markCodeInput)) return { ok: false, wroteAny: false, boxes: null };
          wrote = true;
        }
      } else {
        for (var i = 0; i < boxes.length; i++) {
          var b = boxes[i];
          if (!codeRunStillValid(el, boxes, origForm, code.length) ||
              (typeof beforeDigit === 'function' && !beforeDigit(wrote)) || !alive()) {
            return { ok: false, wroteAny: wrote, boxes: null };
          }
          if (!setValue(b, code[i], markCodeInput)) {
            return { ok: false, wroteAny: wrote, boxes: null };
          }
          wrote = true;
        }
      }
      if (!wrote) return { ok: false, wroteAny: false, boxes: null };
      // Record completion BEFORE optional hold cleanup and focus restoration so a page/hold error can never erase it.
      result = { ok: true, wroteAny: true, boxes: boxes };
      // As the password's: a firm leave's hold doesn't keep Dew's own fill out of the box.
      try {
        var codeHold = window.__dewFieldHold;
        if (codeHold && typeof codeHold.endAll === 'function') codeHold.endAll();
      } catch (e) {}
      try {
        var nowActive = deepActiveElement();
        var movedElsewhere = focusLeft ||
          (!!nowActive && nowActive !== document.body && nowActive !== document.documentElement &&
           nowActive !== startFocus && !hasItem(boxes, nowActive));
        var canFocusLast = !movedElsewhere && alive() && codeRunStillValid(el, boxes, origForm, code.length) &&
          (typeof beforeDigit !== 'function' || !!beforeDigit(true));
        var last = boxes[boxes.length - 1];
        if (canFocusLast && last && last.isConnected) {
          try { internalFocusEl = last; last.focus(); } finally { internalFocusEl = null; }
        }
      } catch (e) {}
      try { listShowing = false; highlighted = false; unfollow(); } catch (e) {}
      return result;
    } finally {
      if (codeFocusRoot) removeEvent(codeFocusRoot, 'focusout', onCodeLeave, true);
      activeCodeBoxes = prevCodeBoxes;
      activeCodeForm = prevCodeForm;
    }
  }
  // What the code step asks for, as the page words it: an authenticator app's code (Dew fills one), or one sent to the
  // person's phone or email (theirs to type). An app named anywhere wins ("the code from your app, or one we texted").
  var APP_WORDS = /authenticator|authenticat\w* app|\bauth app|\b(your|an|the|mobile) app\b|two-factor app|2fa app|totp|1password|authy|time-based/i;
  var PHONE_WORDS = /\b(text(ed)?|sms|phone|mobile|cell|whatsapp)\b|ending in \d|\+\d[\d\s•*-]{4,}|[•*]{2,}\s?\d{2}/i;
  var EMAIL_WORDS = /e-?mail|inbox|@[a-z0-9-]+\./i;
  // The words a code step shows: the box's own, its form and what's around it (a heading above it says "We texted a code
  // to …"), the page's headings and its title. What the page shows (innerText leaves out a step it hid), not every
  // hidden form's labels.
  function wordsAround(el) {
    var text = [el.getAttribute('aria-label'), el.getAttribute('placeholder'), el.name, el.labels && el.labels.length ? el.labels[0].textContent : ''].join(' ');
    var f = formOf(el), n = f || el;
    for (var k = 0; k < (f ? 2 : 4) && n.parentElement && n.parentElement !== document.documentElement; k++) n = n.parentElement;
    text += ' ' + String(n.innerText || n.textContent || '').slice(0, 3000);
    var heads = document.querySelectorAll('h1,h2,h3,legend,[role=heading]');
    for (var h = 0; h < heads.length && h < 20; h++) if (visible(heads[h])) text += ' ' + String(heads[h].innerText || heads[h].textContent || '').slice(0, 200);
    return text + ' ' + document.title;
  }
  // A code step that does more than sign in: a code asked for to turn off two-step verification, confirm access before a
  // change, or approve a withdrawal, payment or deletion. Its code is the person's to give, whatever the button says.
  // Not "reset" or "recovery code": a sign-in's own code step offers both ("Use a recovery code", "request a reset").
  // "Send" only before money (an amount, a currency, funds, a coin): a sign-in's code step says "Send a text instead",
  // "Send push", "Send the code again"; and not "send … to …", which "Send the code to my phone" is too. "Buy" and "sell"
  // as whole words ("Seller Central" is a sign-in). Not "order" ("in order to keep your account safe") or "Verify it's
  // you", which Google words both its sign-in and its re-checks with.
  var NOT_SIGN_IN_STEP = /\b(disabl\w*|turn(ing)? off|deactivat\w*|remov\w*|delet\w*|withdraw\w*|transfer\w*|payments?|pay|buy(s|ing)?|sell(s|ing)?|send\s+([$€£¥]|\d|money|funds|payments?|crypto|bitcoin|ether|(btc|eth|usdc|usdt|sol)\b)|purchas\w*|authori[sz]\w*|approv\w*|close (your |my |the )?account|regenerat\w*|confirm access|sudo|re-?authenticat\w*|(change|update) (your |my |the )?(password|email|phone|number|two-factor|2fa))\b/i;
  function codeKind(el) {
    var text = wordsAround(el);
    if (APP_WORDS.test(text)) return 'app';
    if (PHONE_WORDS.test(text)) return 'phone';
    if (EMAIL_WORDS.test(text)) return 'email';
    return 'unknown';
  }
  function pairedPasswordFor(userEl, form) {
    if (!userEl) return null;
    if (watchedPass && isValidLoginPass(watchedPass) && formOf(watchedPass) === form) return watchedPass;
    var rawBoxes = form ? allFormControls(form) : ((userEl.getRootNode ? userEl.getRootNode() : document).querySelectorAll('input[type=password]'));
    var boxes = [];
    for (var bi = 0; bi < rawBoxes.length; bi++) {
      var b = rawBoxes[bi];
      if (b.tagName === 'INPUT' && isPass(b) && isValidLoginPass(b) && formOf(b) === form) {
        boxes[boxes.length] = b;
      }
    }
    return boxes.length === 1 ? boxes[0] : null;
  }
  function publishFields(force) {
    if (!token) return;
    var anchor = watchedPass || watchedUser || watchedNew;
    if (!anchor) return;
    var form = formOf(anchor);
    var role = isPass(anchor) ? (typeOf(anchor) || 'current-password') : 'username';
    var paired = role === 'username' ? pairedPasswordFor(anchor, form) : null;
    var pairedType = paired ? typeOf(paired) : null;
    var fid = fieldIdFor(anchor, form, role, paired, pairedType);
    if (!force && announced && reportedMeta && reportedMeta.el === anchor &&
        reportedMeta.id === fid && reportedMeta.form === form && reportedMeta.role === role &&
        reportedMeta.pairedPass === paired && reportedMeta.pairedPassType === pairedType &&
        !reportedMeta.pairedDetached) {
      return;
    }
    if (!streamDocEl && document.documentElement) streamDocEl = document.documentElement;
    announced = true;
    streamPosted = true;
    reportedMeta = { el: anchor, id: fid, form: form, role: role, pairedPass: paired, pairedPassType: pairedType, pairedDetached: false };
    post({ __proto__: null, type: 'fields', token: token, hasPassword: !!(watchedPass || watchedNew), fieldId: fid });
  }
  function announce() { publishFields(false); }
  function postHide() {
    focusSent = false;
    listSeq++;
    post({ __proto__: null, type: 'hide', token: token, seq: listSeq });
  }
  function matchesLiveFocus(expectedEl, meta, afterWrite) {
    if (!expectedEl) return false;
    var liveActive = deepActiveElement();
    if (liveActive === expectedEl) return true;
    if (afterWrite && isApprovedManualFocusTarget(liveActive)) return true;
    if (isTop && meta && meta.unfocusedPointer && (!liveActive || liveActive === document.body || liveActive === document.documentElement)) {
      return true;
    }
    return false;
  }
  function clearUnfocusedPointer(t) {
    if (!focusedMeta || !focusedMeta.unfocusedPointer || t === focusedMeta.el) return;
    if (t === internalFocusEl || (activeManualFill && isApprovedManualFocusTarget(t))) return;
    var prev = focusedMeta.el;
    var wasReported = !!(reportedMeta && reportedMeta.el === prev);
    focusedMeta = null;
    listShowing = false;
    highlighted = false;
    if (focusedEl === prev) { focusedEl = null; focusSent = false; unfollow(); }
    selectionGen++;
    retireBinding(prev);
    if (lastSelectedEl === prev) { lastSelectedEl = null; lastSelectedForm = null; }
    listSeq++;
    post({ __proto__: null, type: 'blur', token: token, seq: listSeq, detached: true });
    // Keep intentional title-bar fills working with a fresh monotonic fieldId after pointer target leaves.
    if (wasReported && prev && prev.isConnected && prev.ownerDocument === document &&
        ((isPass(prev) && isValidLoginPass(prev)) || isValidLoginUser(prev))) {
      publishFields(true);
    }
  }
  function clearUnfocusedPointerIfFocused() {
    if (!focusedMeta || !focusedMeta.unfocusedPointer) return;
    var postFillActive = deepActiveElement();
    if (postFillActive && postFillActive !== document.body && postFillActive !== document.documentElement) {
      focusedMeta.unfocusedPointer = false;
    }
  }
  function onWinBlur() {
    if (!focusedMeta || !focusedMeta.unfocusedPointer) return;
    var a = deepActiveElement();
    if (a && a !== document.body && a !== document.documentElement && a !== focusedMeta.el) {
      clearUnfocusedPointer(a);
    }
  }
  var focusedEl = null, postedRect = null, placeWatch = null;
  function postFocus(el, fromPointerDown) {
    if (!el || !el.isConnected || el.ownerDocument !== document) return;
    if (!streamDocEl && document.documentElement) streamDocEl = document.documentElement;
    focusedEl = el;
    lastFocusEl = el;
    lastFocusGen = streamGen;
    var empty = el.value === '';
    focusSent = empty;
    streamPosted = true;
    listSeq++;
    var code = isWatchedCode(el);
    var field = code ? 'code' : isPass(el) ? 'password' : 'username';
    var exactRole = code ? 'code' : isPass(el) ? (typeOf(el) || 'current-password') : 'username';
    var form = formOf(el);
    var paired = exactRole === 'username' ? pairedPasswordFor(el, form) : null;
    var pairedType = paired ? typeOf(paired) : null;
    var fid = fieldIdFor(el, form, exactRole, paired, pairedType);
    var liveAtReport = deepActiveElement();
    var noFocusedEl = !liveAtReport || liveAtReport === document.body || liveAtReport === document.documentElement;
    var preserveUnfocused = !!(fromPointerDown === 'preserve' && focusedMeta && focusedMeta.el === el && focusedMeta.id === fid && focusedMeta.unfocusedPointer);
    var unfocusedPointer = !!(isTop && (fromPointerDown === true || preserveUnfocused) && liveAtReport !== el && noFocusedEl);
    focusedMeta = { el: el, id: fid, form: form, role: exactRole, pairedPass: paired, pairedPassType: pairedType, pairedDetached: false, unfocusedPointer: unfocusedPointer };
    postedRect = rectOf(el);
    post({ __proto__: null, type: 'focus', token: token, field: field, fieldId: fid,
           rect: postedRect, dpr: window.devicePixelRatio || 1,
           empty: empty, typed: !code && watchedUser && watchedUser !== el ? String(watchedUser.value || '').slice(0, 256) : '', seq: listSeq });
    if (empty && !isTop) { try { window.parent.postMessage({ __dewPwOffset: { token: token, x: 0, y: 0 } }, '*'); } catch (e) {} }
  }
  function detachInputWatch(el) {
    if (!el) return;
    removeEvent(el, 'input', onWatchedInput);
    removeEvent(el, 'focusout', onWatchedFocusOut);
    removeEvent(el, 'keydown', onWatchedKeyDown, true);
    if (watchedInputs && wsDelete) wsDelete(watchedInputs, el);
  }
  function onWatchedInput(e) {
    var el = e.currentTarget;
    if (!el || el.ownerDocument !== document) {
      detachInputWatch(el);
      return;
    }
    if (deepActiveElement() !== el || el === watchedNew) return;
    if (isContinuationCodeBox(el) || (isWatchedCode(el) && el !== watchedCode)) {
      if (el.value !== '') postHide();
      return;
    }
    if (el.value === '') postFocus(el); else postHide();
  }
  function onWatchedFocusOut(e) {
    var el = e.currentTarget;
    if (!el || el.ownerDocument !== document) {
      detachInputWatch(el);
      return;
    }
    var dest = e && e.relatedTarget;
    var deepDest = deepFocusFrom(dest);
    if (activeManualFill) {
      if (deepDest && isApprovedManualFocusTarget(deepDest)) return;
      selectionGen++;
    }
    // An in-page departure moves focus to another element in the page (non-null relatedTarget != el) or blurs while
    // the document still holds focus. Native picker / title-bar / Touch-ID blur leaves the WebView (relatedTarget == null,
    // document.hasFocus() == false), preserving the focused binding for the pending fill.
    var hasDocFocus = false;
    if (docHasFocus) { try { hasDocFocus = !!docHasFocus(document); } catch (err) {} }
    var leftToPage = !!(dest && dest !== el) || hasDocFocus;
    focusSeq++;
    listSeq++;
    if (focusedEl === el) { focusedEl = null; focusSent = false; unfollow(); }
    if (leftToPage) {
      listShowing = false;
      highlighted = false;
      selectionGen++;
      var wasFocused = !!(focusedMeta && focusedMeta.el === el);
      var wasReported = !!(reportedMeta && reportedMeta.el === el);
      if (wasFocused) focusedMeta = null;
      retireBinding(el);
      if (lastSelectedEl === el) { lastSelectedEl = null; lastSelectedForm = null; }
      post({ __proto__: null, type: 'blur', token: token, seq: listSeq, detached: true });
      // Keep intentional title-bar fills working with a fresh monotonic fieldId after focus leaves.
      if (wasReported && el.isConnected && el.ownerDocument === document &&
          ((isPass(el) && isValidLoginPass(el)) || isValidLoginUser(el))) {
        publishFields(true);
      }
      return;
    }
    post({ __proto__: null, type: 'blur', token: token, seq: listSeq });
  }
  function isWatchedCode(el) {
    return !!el && (el === watchedCode || !!(codeInputs && wsHas && wsHas(codeInputs, el)));
  }
  function onWatchedKeyDown(e) {
    // The user's own keys only: page script must not drive the list (a synthetic Enter would ask for a fill).
    if (!e.isTrusted) return;
    var el = e.currentTarget;
    if (!el || el.ownerDocument !== document) {
      detachInputWatch(el);
      return;
    }
    var key = { ArrowUp: 'up', ArrowDown: 'down', Enter: 'enter', Escape: 'escape' }[e.key];
    if (key && listShowing && (key !== 'enter' || highlighted)) {
      e.preventDefault(); e.stopPropagation();
      post({ __proto__: null, type: 'key', token: token, key: key });
      return;
    }
    if (e.key === 'Enter' && !isWatchedCode(el) && isPass(el)) {
      var gen = streamGen;
      setTimer(window, function () { if (gen === streamGen) capture(); }, 0);
    }
  }
  function attachInputWatch(el) {
    if (!el) return;
    watchShadowRoot(el, true);
    if (watchedInputs && wsHas(watchedInputs, el)) return;
    if (watchedInputs) wsAdd(watchedInputs, el);
    addEvent(el, 'input', onWatchedInput);
    addEvent(el, 'focusout', onWatchedFocusOut);
    addEvent(el, 'keydown', onWatchedKeyDown, true);
  }
  function watch(c) {
    [c.user, c.pass, c.fresh].forEach(function (el) {
      if (!el) return;
      if (el === watchedCode) watchedCode = null;
      if (codeInputs && wsDelete) wsDelete(codeInputs, el);
      attachInputWatch(el);
    });
    // Replace the watched form atomically so focusing a username-only form never retains another form's password box.
    watchedUser = c.user || null;
    watchedPass = c.pass || null;
    watchedNew = c.fresh || null;
    syncActiveShadowObservers();
    if (!NATIVE && watchHandle) watchHandle.wake();
    announce();
    if (NATIVE) { settleTypeWatch(); if (watchHandle) watchHandle.wake(); }
  }
  // A code box the person is in: its list (the page's logins with a one-time code) shows while it's empty.
  function watchCode(el) {
    if (el === watchedPass) watchedPass = null;
    if (el === watchedNew) watchedNew = null;
    if (el === watchedUser) watchedUser = null;
    watchedCode = el;
    if (codeInputs) wsAdd(codeInputs, el);
    attachInputWatch(el);
    syncActiveShadowObservers();
    if (watchHandle && watchHandle.wake) watchHandle.wake();
  }
  function hasAutocompleteToken(el, wanted) {
    var ac = String((attrOf ? attrOf(el, 'autocomplete') : (el.getAttribute && el.getAttribute('autocomplete'))) || el.autocomplete || '').toLowerCase();
    if (!ac) return false;
    var parts = ac.trim().split(/\s+/);
    for (var i = 0; i < parts.length; i++) if (parts[i] === wanted) return true;
    return false;
  }
  function isCodeLikeUser(el) {
    if (!el || el.tagName !== 'INPUT') return false;
    return isWatchedCode(el) || hasAutocompleteToken(el, 'one-time-code') || typeOf(el) === 'one-time-code';
  }
  function isCodeLikePass(el) {
    if (isCodeLikeUser(el)) return true;
    if (el && el.tagName === 'INPUT' && !el.isConnected && !isPass(el)) {
      var t = String((attrOf ? attrOf(el, 'type') : (el.getAttribute && el.getAttribute('type'))) || el.type || '').toLowerCase();
      if (t === 'tel' || t === 'number') return true;
      var im = String((attrOf ? attrOf(el, 'inputmode') : (el.getAttribute && el.getAttribute('inputmode'))) || el.inputMode || '').toLowerCase();
      if (im === 'numeric') return true;
      if (el.maxLength > 0 && el.maxLength <= 8) return true;
      var hint = [el.name, el.id, el.placeholder, attrOf ? attrOf(el, 'aria-label') : ''].join(' ');
      if (/(?:otp|totp|mfa|2fa|two.?factor|passcode|pin\b|code\b|one.?time)/i.test(hint)) return true;
    }
    return false;
  }
  function capture(form, useRetiring) {
    var pass = (watchedNew && !isCodeLikePass(watchedNew) && watchedNew.value) ? watchedNew
      : (watchedPass && !isCodeLikePass(watchedPass) ? watchedPass : null);
    var user = watchedUser && !isCodeLikeUser(watchedUser) ? watchedUser : null;
    if (form && form.querySelectorAll) {
      var controls = allFormControls(form), inputs = [];
      for (var ci = 0; ci < controls.length; ci++) if (controls[ci].tagName === 'INPUT') inputs[inputs.length] = controls[ci];
      var list = inputs.length ? fields.formFields(inputs[0]) : [];
      // A sign-up or change-password form saves its new password; a login its current one.
      var p = ofType(list, 'new-password', true) || ofType(list, 'current-password', true);
      if (p && isCodeLikePass(p)) p = null;
      if (!p) p = inputs.filter(function (i) { return isPass(i) && i.value && !isCodeLikePass(i) && !typeOf(i); })[0] || null; // unknown password box
      if (p) {
        pass = p;
        // Require any watched username fallback to belong to the submitted form (two-step logins use controller history).
        user = ofType(list, 'username') || (user && formOf(user) === form ? user : null);
      } else if (!inputs.some(function (i) { return isPass(i) && !isCodeLikePass(i); })) {
        // Username-only step of a two-step login.
        pass = null;
        var named = ofType(list, 'username', true) || (user && user.value && formOf(user) === form ? user : null);
        user = named ||
               inputs.filter(function (i) { return isText(i) && visible(i) && i.value && !isCodeLikeUser(i) && i.matches(USER); })[0] ||
               inputs.filter(function (i) { return isText(i) && visible(i) && i.value && !isCodeLikeUser(i) && !typeOf(i); })[0] || null;
      } else {
        if (pass && formOf(pass) !== form) pass = null;
        if (user && formOf(user) !== form) user = null;
      }
    } else if (pass && user && formOf(pass) !== formOf(user)) {
      user = null;
    }
    if (pass && isCodeLikePass(pass)) pass = null;
    if (user && isCodeLikeUser(user)) user = null;
    var password = pass ? String(pass.value || '') : '';
    var username = user ? String(user.value || '').trim() : '';
    if (password) {
      var key = username + '\u0001' + password;
      if (key === lastPosted) return;
      lastPosted = key;
      post({ __proto__: null, type: 'submit', token: token, username: username.slice(0, 512), password: password.slice(0, 1024) }, useRetiring);
    } else if (username && !(pass && pass.isConnected)) {
      var ukey = username + '\u0001';
      if (ukey === lastPosted) return;
      lastPosted = ukey;
      post({ __proto__: null, type: 'username', token: token, username: username.slice(0, 512) }, useRetiring);
    }
  }
  function isValidLoginPass(el) {
    if (!el || !el.isConnected || el.ownerDocument !== document || !isPass(el) ||
        isDisabled(el) || el.readOnly || !visible(el) || isCodeLikePass(el)) return false;
    var info = fields.field(el);
    if (info && info.group === 'card') return false;
    var t = typeOf(el);
    if (t === 'new-password' || t === 'confirm-password') return false;
    return true;
  }
  function isValidLoginUser(el) {
    if (!el || !el.isConnected || el.ownerDocument !== document || !isText(el) ||
        isDisabled(el) || el.readOnly || isCodeLikeUser(el)) return false;
    var info = fields.field(el);
    if (!info || info.type !== 'username') return false;
    return true;
  }
  // The login form a fill goes to: the watched fields (re-verified right before writing so an input repurposed, hidden,
  // or moved to another form never receives a credential), else (nothing focused yet) the page's first.
  function findLogin(agent, expectedFieldId, fromFocus) {
    if (watchedPass && (!watchedPass.isConnected || watchedPass.ownerDocument !== document || !isPass(watchedPass))) watchedPass = null;
    if (watchedUser && (!watchedUser.isConnected || watchedUser.ownerDocument !== document || !isText(watchedUser))) watchedUser = null;
    var user = (watchedUser && isValidLoginUser(watchedUser)) ? watchedUser : null;
    var pass = (watchedPass && isValidLoginPass(watchedPass)) ? watchedPass : null;
    // For Dew Agent, a step the page has put away (an email and password step hidden or gone once the code step shows)
    // isn't the sign-in in front of it; a hidden username beside a shown password still is.
    if (agent) {
      if (user && !pass && !visible(user)) user = null;
    }
    var wantId = !agent && typeof expectedFieldId === 'number' && expectedFieldId > 0 ? expectedFieldId : 0;
    var requireFocus = !agent && fromFocus === true;
    var explicitTitleBar = !agent && fromFocus === false;
    if (user && pass && formOf(user) !== formOf(pass)) {
      if (wantId && fieldIdOf(user) === wantId) pass = null;
      else if (wantId && fieldIdOf(pass) === wantId) user = null;
      else user = null;
    }
    var matchedMeta = null;
    if (wantId) {
      var meta = requireFocus
        ? ((focusedMeta && focusedMeta.id === wantId) ? focusedMeta : null)
        : (explicitTitleBar
            ? ((reportedMeta && reportedMeta.id === wantId) ? reportedMeta : null)
            : ((focusedMeta && focusedMeta.id === wantId) ? focusedMeta : ((reportedMeta && reportedMeta.id === wantId) ? reportedMeta : null)));
      if (!meta || !meta.el || !meta.el.isConnected || meta.el.ownerDocument !== document ||
          formOf(meta.el) !== meta.form || fieldIdOf(meta.el) !== wantId) {
        return { user: null, pass: null, meta: null, incomplete: false };
      }
      // Chromium can change document.activeElement while the WebView is unfocused (during Touch ID) without firing
      // focusout/focusin: verify the live focused element directly for focus-bound fills.
      if (requireFocus && !matchesLiveFocus(meta.el, meta, false)) {
        return { user: null, pass: null, meta: null, incomplete: false };
      }
      if (meta.role === 'current-password') {
        if (!isValidLoginPass(meta.el) || typeOf(meta.el) !== 'current-password' || pass !== meta.el) {
          return { user: null, pass: null, meta: null, incomplete: false };
        }
        if (user && formOf(user) !== meta.form) user = null;
      } else if (meta.role === 'username') {
        if (!isValidLoginUser(meta.el) || typeOf(meta.el) !== 'username' || user !== meta.el) {
          return { user: null, pass: null, meta: null, incomplete: false };
        }
        if (meta.pairedPass) {
          if (meta.pairedDetached || !isValidLoginPass(meta.pairedPass) || formOf(meta.pairedPass) !== meta.form ||
              typeOf(meta.pairedPass) !== meta.pairedPassType) {
            return { user: null, pass: null, meta: null, incomplete: true };
          }
          pass = meta.pairedPass;
        } else {
          // Genuine username-only step at selection time: do not fill a password field injected during Touch ID.
          pass = null;
        }
      } else {
        return { user: null, pass: null, meta: null, incomplete: false };
      }
      matchedMeta = meta;
    } else if (requireFocus) {
      if (!focusedEl || !focusedEl.isConnected || !matchesLiveFocus(focusedEl, focusedMeta, false)) {
        return { user: null, pass: null, meta: null, incomplete: false };
      }
    }
    if (!user && !pass) {
      var c = null, all = Array.prototype.slice.call(document.querySelectorAll('input'));
      for (var i = 0; i < all.length && !c; i++) { var k = isPass(all[i]) && classify(all[i]); if (k && k.list) c = k; }
      // Dew Agent's sign-in on a first step with only a username (an email, then Next): nothing is watched until a field is
      // focused, so the step is looked for here. Never a sign-up form's username (a new password and no current one).
      for (var j = 0; agent && j < all.length && !c; j++) { var u = isText(all[j]) && classify(all[j]); if (u && u.field === 'username' && u.list) c = u; }
      if (c) {
        pass = c.pass && isValidLoginPass(c.pass) ? c.pass : null;
        user = c.user && isValidLoginUser(c.user) ? c.user : null;
        if (user && pass && formOf(user) !== formOf(pass)) user = null;
      }
    }
    if (user && !pass && !matchedMeta) {
      // No current password next to the username: the form's only password box, as Dew's old script filled. Re-applies
      // full live role/editability/visibility and exact form ownership.
      var userForm = formOf(user);
      var rawBoxes = userForm ? allFormControls(userForm) : ((user.getRootNode ? user.getRootNode() : document).querySelectorAll('input[type=password]'));
      var boxes = [];
      for (var bi = 0; bi < rawBoxes.length; bi++) {
        var b = rawBoxes[bi];
        if (b.tagName === 'INPUT' && isPass(b) && isValidLoginPass(b) && formOf(b) === userForm) {
          boxes[boxes.length] = b;
        }
      }
      if (boxes.length === 1) pass = boxes[0];
    }
    return { user: user, pass: pass, meta: matchedMeta, incomplete: false };
  }
  function fill(username, password, agent, code, expectedFieldId, notExpired, onSubmitDone, fromFocus) {
    drainMutations();
    var startGen = streamGen;
    var startSelGen = selectionGen;
    var requireFocus = !agent && fromFocus === true;
    var alive = function () {
      return streamGen === startGen && canaryIntact() &&
        (!streamDocEl || document.documentElement === streamDocEl) &&
        (typeof notExpired !== 'function' || !!notExpired());
    };
    if (!alive()) return { __proto__: null, user: false, pass: false, submitted: false };
    if (agent && nativeForm && !nativeForm(6, document)) return { __proto__: null, user: false, pass: false, submitted: false, incomplete: true };
    var found = findLogin(agent, expectedFieldId, fromFocus), user = found.user, pass = found.pass, meta = found.meta;
    if (found.incomplete) return { __proto__: null, user: false, pass: false, submitted: false, incomplete: true };
    // Dew Agent fills only a form that does nothing but sign in.
    if (agent && (user || pass) && !loginOnly(user, pass)) return { __proto__: null, user: false, pass: false, submitted: false, notLogin: true };
    // A code box in the sign-in form itself: filled with the login's code unless the page wants a texted or emailed one,
    // and the form isn't sent without it. A page whose words say the step does more than sign in gets nothing at all.
    var form = agent && (user || pass) ? formOf(pass || user) : null;
    var origUserForm = user ? formOf(user) : null;
    var origUserType = user ? typeOf(user) : null;
    var origPassForm = pass ? formOf(pass) : null;
    var origPassType = pass ? typeOf(pass) : null;
    // Pin the form, submitter (even if currently disabled before input handlers enable it), and effective destination
    // BEFORE the first credential write so synchronous input callbacks cannot redirect or substitute the submitter.
    var initialSend = agent && (user || pass) ? sendCheck(pass || user) : { ok: false, button: null, name: null };
    var initialBtn = initialSend.ok ? initialSend.button : (!initialSend.button && form ? findSubmitButton(form, true) : null);
    var initialDest = (form && initialBtn) ? submitDestination(form, initialBtn) : null;
    var initialFormDest = (agent && form) ? submitDestination(form, null) : null;
    var initialAnyBtn = initialBtn || initialSend.button || null;
    var initialAnyDest = (agent && form && initialAnyBtn) ? submitDestination(form, initialAnyBtn) : initialFormDest;
    var agentDestIntact = function () {
      if (!agent || !form) return true;
      if (!form.isConnected || form.ownerDocument !== document) return false;
      var liveFormDest = submitDestination(form, null);
      if (!initialFormDest || !liveFormDest || liveFormDest !== initialFormDest) return false;
      if (initialBtn) {
        if (!initialDest || !initialBtn.isConnected || initialBtn.ownerDocument !== document ||
            formOf(initialBtn) !== form || !isSubmitControl(initialBtn) || !visible(initialBtn)) return false;
        var liveName = nameOf(initialBtn);
        if (!SIGN_IN_BUTTON.test(liveName) || NOT_ONLY_SIGN_IN.test(liveName)) return false;
        if (submitDestination(form, initialBtn) !== initialDest) return false;
        var firstEnabled = findSubmitButton(form, false);
        if (firstEnabled && firstEnabled !== initialBtn) return false;
        if (!firstEnabled && findSubmitButton(form, true) !== initialBtn) return false;
      } else if (initialAnyBtn) {
        if (!initialAnyDest || !initialAnyBtn.isConnected || initialAnyBtn.ownerDocument !== document ||
            formOf(initialAnyBtn) !== form || !isSubmitControl(initialAnyBtn) || !visible(initialAnyBtn)) return false;
        var liveActive = findSubmitButton(form, false);
        if (liveActive && liveActive !== initialAnyBtn) return false;
        if (submitDestination(form, initialAnyBtn) !== initialAnyDest) return false;
      } else {
        var newEnabled = findSubmitButton(form, false);
        if (newEnabled) {
          var newDest = submitDestination(form, newEnabled);
          if (!newDest || newDest !== initialFormDest) return false;
          var newName = nameOf(newEnabled);
          if (!SIGN_IN_BUTTON.test(newName) || NOT_ONLY_SIGN_IN.test(newName)) return false;
        }
        var newDisabled = !newEnabled ? findSubmitButton(form, true) : null;
        if (newDisabled) {
          var newDisDest = submitDestination(form, newDisabled);
          if (!newDisDest || newDisDest !== initialFormDest) return false;
        }
      }
      return true;
    };
    if (agent && form && !agentDestIntact()) return { __proto__: null, user: false, pass: false, submitted: false, incomplete: true };
    var codeEl = form ? findCode(form) : null, kind = codeEl ? codeKind(codeEl) : null;
    if (codeEl && NOT_SIGN_IN_STEP.test(wordsAround(codeEl))) return { __proto__: null, user: false, pass: false, submitted: false, notLogin: true };
    // Only into a sign-in Dew sends itself: a code left in a form Dew doesn't send would sit there for anyone to read.
    // An initially disabled pinned sign-in button may become enabled after credentials are written; inlineCodeCheck verifies it live.
    var useCode = !!(codeEl && typeof code === 'string' && kind !== 'phone' && kind !== 'email' && initialBtn);
    // Snapshot the full ordered code-box run BEFORE the first credential write so callbacks cannot swap later boxes.
    var initialCodeBoxes = useCode ? codeBoxes(codeEl, code.length) : null;
    if (useCode && (!initialCodeBoxes || !initialCodeBoxes.length)) useCode = false;
    var metaStillValid = function (afterWrite) {
      drainMutations();
      if (requireFocus) {
        var focusExpected = meta ? meta.el : focusedEl;
        if (!matchesLiveFocus(focusExpected, meta || focusedMeta, afterWrite)) return false;
      }
      if (!meta) return true;
      if (!meta.el || !meta.el.isConnected || meta.el.ownerDocument !== document ||
          formOf(meta.el) !== meta.form || fieldIdOf(meta.el) !== meta.id) return false;
      if (meta.role === 'current-password') return isValidLoginPass(meta.el) && typeOf(meta.el) === 'current-password';
      if (meta.role === 'username') {
        if (!isValidLoginUser(meta.el) || typeOf(meta.el) !== 'username') return false;
        if (meta.pairedPass && (meta.pairedDetached || !isValidLoginPass(meta.pairedPass) ||
            formOf(meta.pairedPass) !== meta.form || typeOf(meta.pairedPass) !== meta.pairedPassType)) {
          return false;
        }
        return true;
      }
      return false;
    };
    var canFillUser = !!(user && typeof username === 'string' && metaStillValid(false) &&
      (agent || selectionGen === startSelGen) &&
      formOf(user) === origUserForm && isValidLoginUser(user) &&
      (origUserType !== 'username' || typeOf(user) === 'username') && alive());
    var wantPass = !!(pass && typeof password === 'string');
    var filledUser = false, userWriteFailed = false;
    var filledPass = false, passWriteFailed = false;
    var prevFillPass = activeFillPass, prevFillForm = activeFillForm, prevFillPassType = activeFillPassType, prevManual = activeManualFill;
    var fillFocusRoot = null, onFillFocusOut = null;
    if (!agent) {
      activeFillPass = pass || null;
      activeFillForm = origPassForm;
      activeFillPassType = origPassType;
      activeManualFill = true;
      var anchorFocus = user || pass;
      fillFocusRoot = (anchorFocus && anchorFocus.getRootNode) ? anchorFocus.getRootNode() : document;
      onFillFocusOut = function (e) {
        var dest = e && e.relatedTarget;
        var deepDest = deepFocusFrom(dest);
        if (!deepDest || !isApprovedManualFocusTarget(deepDest)) selectionGen++;
      };
      if (fillFocusRoot) addEvent(fillFocusRoot, 'focusout', onFillFocusOut, true);
    }
    try {
      if (canFillUser) {
        filledUser = setValue(user, username);
        if (!filledUser) userWriteFailed = true;
      }
      // A firm leave's hold (`PageFocusScripts.leaveField`) doesn't keep Dew's own fill out of the field.
      if ((wantPass || filledUser) && !userWriteFailed) {
        try {
          var fillHold = window.__dewFieldHold;
          if (fillHold && typeof fillHold.endAll === 'function') fillHold.endAll();
        } catch (e) {}
      }
      // Re-verify selected field binding, selection generation, live activeElement, visibility, editability, form ownership,
      // login-only, pinned submit destination (for Dew Agent), and deadline LAST.
      var userStillValid = !filledUser || (user.isConnected && user.ownerDocument === document &&
        formOf(user) === origUserForm && isValidLoginUser(user) &&
        (origUserType !== 'username' || typeOf(user) === 'username'));
      var canFillPass = wantPass && !userWriteFailed && metaStillValid(filledUser) && userStillValid &&
        (agent || selectionGen === startSelGen) &&
        isValidLoginPass(pass) && formOf(pass) === origPassForm &&
        (origPassType !== 'current-password' || typeOf(pass) === 'current-password') &&
        (!agent || (loginOnly(filledUser ? user : null, pass) && agentDestIntact())) && alive();
      if (canFillPass) {
        filledPass = setValue(pass, password);
        if (!filledPass) passWriteFailed = true;
      }
    } finally {
      if (fillFocusRoot && onFillFocusOut) removeEvent(fillFocusRoot, 'focusout', onFillFocusOut, true);
      activeFillPass = prevFillPass;
      activeFillForm = prevFillForm;
      activeFillPassType = prevFillPassType;
      activeManualFill = prevManual;
    }
    var destChanged = agent && !!form && (filledUser || filledPass) && !agentDestIntact();
    var incomplete = (wantPass && !filledPass) || userWriteFailed || passWriteFailed || destChanged;
    try {
      if (filledPass && alive() && pass.isConnected && metaStillValid(true) &&
          isValidLoginPass(pass) && formOf(pass) === origPassForm &&
          (origPassType !== 'current-password' || typeOf(pass) === 'current-password') &&
          (agent || selectionGen === startSelGen)) {
        try { internalFocusEl = pass; pass.focus(); } finally { internalFocusEl = null; }
      } else if (filledUser && !incomplete && alive() && user.isConnected && metaStillValid(true) &&
                 isValidLoginUser(user) && formOf(user) === origUserForm &&
                 (origUserType !== 'username' || typeOf(user) === 'username') &&
                 (agent || selectionGen === startSelGen)) {
        try { internalFocusEl = user; user.focus(); } finally { internalFocusEl = null; }
      }
    } catch (e) {}
    clearUnfocusedPointerIfFocused();
    if (!agent && (filledUser || filledPass)) {
      var liveAfterFill = deepActiveElement();
      if (liveAfterFill && liveAfterFill !== document.body && liveAfterFill !== document.documentElement &&
          (!focusedMeta || focusedMeta.el !== liveAfterFill) &&
          ((liveAfterFill === pass && isValidLoginPass(pass)) || (liveAfterFill === user && isValidLoginUser(user)))) {
        postFocus(liveAfterFill);
      }
    }
    // Recheck pinned form/button/destination after focus callbacks before inline code or button guidance.
    if (agent && !!form && (filledUser || filledPass) && !agentDestIntact()) incomplete = true;
    var codeRes = { ok: false, wroteAny: false, boxes: null };
    var inlineCodeCheck = function () {
      var liveTarget = filledPass ? pass : user;
      if (incomplete || !metaStillValid(true)) return false;
      if (!codeEl || !initialCodeBoxes || !codeRunStillValid(codeEl, initialCodeBoxes, form, typeof code === 'string' ? code.length : 0) ||
          !liveTarget || !liveTarget.isConnected || formOf(liveTarget) !== form) return false;
      if (filledUser && (!isValidLoginUser(user) || formOf(user) !== form ||
          (origUserType === 'username' && typeOf(user) !== 'username'))) return false;
      if (filledPass && (!isValidLoginPass(pass) || formOf(pass) !== form ||
          (origPassType === 'current-password' && typeOf(pass) !== 'current-password'))) return false;
      if (!loginOnly(filledUser ? user : null, filledPass ? pass : null)) return false;
      if (NOT_SIGN_IN_STEP.test(wordsAround(codeEl))) return false;
      var liveCodeKind = codeKind(codeEl);
      if (liveCodeKind === 'phone' || liveCodeKind === 'email') return false;
      var liveSend = sendCheck(liveTarget);
      if (!liveSend.ok || !initialBtn || liveSend.button !== initialBtn) return false;
      var liveDest = form ? submitDestination(form, liveSend.button) : null;
      if (!form || !initialDest || !liveDest || liveDest !== initialDest) return false;
      return true;
    };
    if (useCode && !incomplete && inlineCodeCheck() && alive()) {
      codeRes = fillCode(code, codeEl, notExpired, inlineCodeCheck, initialCodeBoxes);
    }
    var filledCode = codeRes.ok;
    if (agent && codeRes.wroteAny && !filledCode) incomplete = true;
    if (agent && !!form && (filledUser || filledPass) && !agentDestIntact()) incomplete = true;
    listShowing = false; highlighted = false; unfollow();
    var sendTarget = filledPass ? pass : user;
    var sent = agent && !incomplete && (filledUser || filledPass) && (!codeEl || filledCode) && alive()
      ? send(sendTarget, {
          user: filledUser ? user : null,
          pass: filledPass ? pass : null,
          origPassType: origPassType,
          codeEl: filledCode ? codeEl : null,
          codeBoxes: filledCode ? codeRes.boxes : null,
          codeLen: filledCode && typeof code === 'string' ? code.length : 0,
          expectedForm: form,
          expectedButton: initialBtn,
          expectedAnyButton: initialAnyBtn,
          expectedDest: initialDest,
          isCodeStep: false,
          notExpired: notExpired,
          onSubmitDone: onSubmitDone
        })
      : { sent: false, pending: false, button: null };
    // A code box left because Dew wouldn't press the form's button: the answer names that button.
    // If an inline code was written into the page but Dew couldn't submit, mark incomplete (matching standalone code).
    if (sent.changed || (filledCode && !sent.sent && !sent.pending)) {
      incomplete = true;
      sent.button = null;
    }
    if (agent && !incomplete && codeEl && !filledCode && (filledPass || filledUser) && alive()) {
      var left = sendCheck(sendTarget);
      if (!left.ok && left.button && left.button === initialAnyBtn) sent.button = left.name;
    }
    var out = { __proto__: null };
    out.user = filledUser; out.pass = filledPass; out.submitted = sent.sent; out.button = sent.button;
    if (incomplete) out.incomplete = true;
    if (sent.pending) out.submitPending = true;
    if (filledCode) out.code = true;
    else if (codeRes.wroteAny) { out.partialCode = true; out.codeKind = kind; }
    else if (codeEl) out.codeKind = kind;
    return out;
  }
  function formOf(el) {
    if (!el || el.nodeType !== 1) return null;
    if (nativeForm) {
      try { return nativeForm(0, el) || null; } catch (e) { return null; }
    }
    try {
      var tag = elTagNameOf ? elTagNameOf(el) : el.tagName;
      if (tag === 'INPUT' && inpFormOf) return inpFormOf(el) || null;
      if (tag === 'BUTTON' && btnFormOf) return btnFormOf(el) || null;
      if (tag === 'SELECT' && selFormOf) return selFormOf(el) || null;
      if (tag === 'TEXTAREA' && taFormOf) return taFormOf(el) || null;
      if (hasAttrOf && hasAttrOf(el, 'form')) return null;
      return elClosestOf ? (elClosestOf(el, 'form') || null) : null;
    } catch (e) { return null; }
  }
  var ASCII_LOWER = {
    __proto__: null,
    A:'a', B:'b', C:'c', D:'d', E:'e', F:'f', G:'g', H:'h', I:'i', J:'j', K:'k', L:'l', M:'m',
    N:'n', O:'o', P:'p', Q:'q', R:'r', S:'s', T:'t', U:'u', V:'v', W:'w', X:'x', Y:'y', Z:'z'
  };
  function asciiLower(s) {
    var out = '';
    for (var i = 0; i < s.length; i++) out += ASCII_LOWER[s[i]] || s[i];
    return out;
  }
  // Effective submission destination of (form, button): resolved action URL, method, target, and enctype, honoring
  // submitter `formaction`/`formmethod`/`formtarget`/`formenctype` overrides via pre-page-JS native getters (failing closed to null).
  function submitDestination(form, button) {
    if (!form) return null;
    if (nativeForm) {
      try {
        var res = nativeForm(1, form, button || null);
        return typeof res === 'string' && res ? res : null;
      } catch (e) { return null; }
    }
    try {
      if (!elTagNameOf || elTagNameOf(form) !== 'FORM') return null;
      if (!formActionOf || !formMethodOf || !formTargetOf || !formEnctypeOf) return null;
      var btag = '';
      if (button) {
        btag = elTagNameOf(button);
        if (btag !== 'BUTTON' && btag !== 'INPUT') return null;
        if (!hasAttrOf) return null;
        if (btag === 'BUTTON' && (!btnFormActionOf || !btnFormMethodOf || !btnFormTargetOf || !btnFormEnctypeOf)) return null;
        if (btag === 'INPUT' && (!inpFormActionOf || !inpFormMethodOf || !inpFormTargetOf || !inpFormEnctypeOf)) return null;
      }
      var readField = function (attrName, fGet, bGet, iGet) {
        if (button && hasAttrOf(button, attrName)) {
          return String((btag === 'BUTTON' ? bGet(button) : iGet(button)) || '');
        }
        return String(fGet(form) || '');
      };
      var act = readField('formaction', formActionOf, btnFormActionOf, inpFormActionOf);
      var met = readField('formmethod', formMethodOf, btnFormMethodOf, inpFormMethodOf);
      // Chromium FormSubmission::Attributes::CopyFrom: an explicit `formtarget` attribute overrides `form.target` even
      // when empty (`formtarget=""`), and `<base target>` fallback applies afterwards to the resulting target string.
      var tgt = readField('formtarget', formTargetOf, btnFormTargetOf, inpFormTargetOf);
      if (!tgt) {
        if (!docQuerySel || !attrOf) return null;
        var baseTgt = docQuerySel(document, 'base[target]');
        if (baseTgt) tgt = String(attrOf(baseTgt, 'target') || '');
      }
      var enc = readField('formenctype', formEnctypeOf, btnFormEnctypeOf, inpFormEnctypeOf);
      return act + '\u0001' + asciiLower(met) + '\u0001' + tgt + '\u0001' + asciiLower(enc);
    } catch (e) { return null; }
  }
  function queryFormRoot(form, selector) {
    if (!form) return null;
    if (nativeForm) {
      try { return nativeForm(4, form, selector) || null; } catch (e) { return null; }
    }
    try {
      var root = nodeRootOf ? nodeRootOf(form) : document;
      if (!root) return null;
      var nt = nodeTypeOf ? nodeTypeOf(root) : root.nodeType;
      if (nt === 9 && docQueryAll) return docQueryAll(root, selector);
      if (nt === 11 && fragQueryAll) return fragQueryAll(root, selector);
      if (nt === 1 && elQueryAll) return elQueryAll(root, selector);
      return null;
    } catch (e) { return null; }
  }
  function listLength(list) {
    if (!list) return 0;
    if (nativeForm) {
      try {
        var n = nativeForm(5, list);
        return typeof n === 'number' && n >= 0 ? n : 0;
      } catch (e) { return 0; }
    }
    try { return nodeListLenOf ? (nodeListLenOf(list) || 0) : (list.length || 0); } catch (e) { return 0; }
  }
  // Every control associated with `form` in exact DOM tree order, including controls linked via `form="..."` and `<input type="image">`.
  function allFormControls(form) {
    var out = { __proto__: null, length: 0 };
    if (!form) return out;
    var list = queryFormRoot(form, 'input,select,textarea,button');
    if (!list) return out;
    var len = listLength(list);
    for (var i = 0; i < len; i++) {
      var el = list[i];
      if (el && el.nodeType === 1 && formOf(el) === form) out[out.length++] = el;
    }
    return out;
  }
  // Dew Agent's fill (`agentFill`): its sign-in form, or, with none on the page, its code step.
  function agentFill(p, notExpired, onSubmitDone) {
    drainMutations();
    if (nativeForm && !nativeForm(6, document)) return { __proto__: null, user: false, pass: false, submitted: false };
    var found = findLogin(true);
    if (found.user || found.pass) {
      // A form that does more than sign in is refused before anything else (no card for a form Dew won't fill).
      if (!loginOnly(found.user, found.pass)) return { __proto__: null, user: false, pass: false, submitted: false, notLogin: true };
      // The password went in: a username or password form now is another sign-in, which the person allows again.
      if (p.codeOnly === true) return { __proto__: null, needsAllow: true };
      return fill(p.username, p.password, true, p.code, undefined, notExpired, onSubmitDone);
    }
    var el = findCode(document);
    if (!el) return { __proto__: null, user: false, pass: false, submitted: false };
    var kind = codeKind(el);
    if (typeof p.code !== 'string' || kind === 'phone' || kind === 'email') return { __proto__: null, codeKind: kind };
    // The code goes only into a sign-in's code step that Dew sends itself: in a form, nothing in it but the code, the
    // page's words not those of turning off two-step verification, confirming access or approving a payment, and a
    // button that only signs in. Anything else is the person's: nothing is filled, so no code sits on the page.
    if (NOT_SIGN_IN_STEP.test(wordsAround(el))) return { __proto__: null, notLogin: true };
    var boxes = codeBoxes(el, p.code.length);
    if (!boxes || !boxes.length) return { __proto__: null, user: false, pass: false, submitted: false };
    var codeForm = formOf(el);
    if (codeForm && !onlyFields(boxes)) return { __proto__: null, notLogin: true };
    // A step Dew can't send itself (no form, no button, or one Dew doesn't take for a sign-in's, like boxes that send
    // themselves or a script's own button) is the person's too, for its own reason; a button that does more isn't.
    var check = sendCheck(el);
    if (!check.ok) return check.name && NOT_ONLY_SIGN_IN.test(check.name) ? { __proto__: null, notLogin: true } : { __proto__: null, codeKind: kind, cantSend: true };
    var origBtn = check.button;
    var origDest = (codeForm && origBtn) ? submitDestination(codeForm, origBtn) : null;
    if (codeForm && !origDest) return { __proto__: null, user: false, pass: false, submitted: false };
    var stepCodeCheck = function () {
      if (!el || !el.isConnected || el.ownerDocument !== document || formOf(el) !== codeForm) return false;
      if (NOT_SIGN_IN_STEP.test(wordsAround(el))) return false;
      if (codeForm && !onlyFields(boxes)) return false;
      var liveKind = codeKind(el);
      if (liveKind === 'phone' || liveKind === 'email') return false;
      var liveSend = sendCheck(el);
      if (!liveSend.ok || !origBtn || liveSend.button !== origBtn) return false;
      var liveDest = codeForm ? submitDestination(codeForm, liveSend.button) : null;
      if (!codeForm || !origDest || !liveDest || liveDest !== origDest) return false;
      return true;
    };
    var codeRes = fillCode(p.code, el, notExpired, stepCodeCheck, boxes);
    if (!codeRes.ok) {
      return codeRes.wroteAny
        ? { __proto__: null, user: false, pass: false, submitted: false, partialCode: true }
        : { __proto__: null, user: false, pass: false, submitted: false };
    }
    var sent = send(el, {
      isCodeStep: true,
      codeBoxes: boxes,
      codeLen: p.code.length,
      expectedForm: codeForm,
      expectedButton: origBtn,
      expectedDest: origDest,
      notExpired: notExpired,
      onSubmitDone: onSubmitDone
    });
    var out = { __proto__: null };
    out.code = true; out.submitted = sent.sent; out.button = sent.button; out.codeKind = kind;
    if (sent.pending) out.submitPending = true;
    else if (!sent.sent) { out.incomplete = true; out.button = null; }
    return out;
  }
  // The person's pick on a code box: the watched box (the one they're in), else the page's first.
  function personCode(code, expectedFieldId, fromFocus, notExpired) {
    drainMutations();
    var startSelGen = selectionGen;
    var el = findCode(document);
    if (!el) return { __proto__: null, code: false };
    var wantId = typeof expectedFieldId === 'number' && expectedFieldId > 0 ? expectedFieldId : 0;
    var requireFocus = fromFocus !== false;
    var meta = wantId ? focusedMeta : null;
    var checkPersonCode = function (afterFirstWrite) {
      drainMutations();
      if (selectionGen !== startSelGen) return false;
      if (wantId) {
        if (!meta || meta.id !== wantId || meta.role !== 'code' ||
            meta.el !== el || formOf(el) !== meta.form || fieldIdOf(el) !== wantId) {
          return false;
        }
      }
      if (requireFocus) {
        if (!matchesLiveFocus(el, meta || focusedMeta, afterFirstWrite)) {
          return false;
        }
      }
      return true;
    };
    if (!checkPersonCode(false)) return { __proto__: null, code: false };
    var boxes = codeBoxes(el, code.length);
    if (!boxes || !boxes.length) return { __proto__: null, code: false };
    var prevManual = activeManualFill;
    activeManualFill = true;
    try {
      return { __proto__: null, code: fillCode(code, el, notExpired, checkPersonCode, boxes).ok };
    } finally {
      activeManualFill = prevManual;
      clearUnfocusedPointerIfFocused();
    }
  }
  // A sign-in form for Dew Agent: no field but the username and password a person would fill (a remember-me box, hidden
  // ones). Any other field with a part in what the form does (a new email, a new or confirm password, a name) makes it
  // something else, which is the person's to send. A form-less sign-in is never sent (`send`).
  function loginOnly(user, pass) {
    // A field named for a new value ("New email", "confirm_password") sets something, whatever the detector took it for.
    if ((user && setsNew(user)) || (pass && setsNew(pass))) return false;
    var el = pass || user, form = formOf(el);
    if (!form) return true;
    var inputs = allFormControls(form);
    for (var i = 0; i < inputs.length; i++) {
      var x = inputs[i], tag = x.tagName;
      if (tag !== 'INPUT' && tag !== 'SELECT' && tag !== 'TEXTAREA') continue;
      var kind = (x.type || '').toLowerCase();
      if (x === user || x === pass || isDisabled(x) || BOXES[kind] === 1) continue;
      // A code box beside the password is a two-step sign-in's (filled with the login's code, or left to the person).
      if (visible(x) && typeOf(x) === 'one-time-code') continue;
      // Fields a person doesn't see (a password step keeps its username in one) don't change what the form visibly
      // does, unless one is named for a new value ("new_email") and would set it.
      if (kind === 'hidden' || !visible(x)) { if (setsNew(x)) return false; continue; }
      return false;
    }
    return true;
  }
  // A code step's form: nothing in it but its code boxes (and the boxes and hidden fields `loginOnly` lets by).
  function onlyFields(keep) {
    var form = formOf(keep[0]);
    if (!form) return true;
    var inputs = allFormControls(form);
    for (var i = 0; i < inputs.length; i++) {
      var x = inputs[i], tag = x.tagName;
      if (tag !== 'INPUT' && tag !== 'SELECT' && tag !== 'TEXTAREA') continue;
      var kind = (x.type || '').toLowerCase();
      if (hasItem(keep, x) || isDisabled(x) || BOXES[kind] === 1) continue;
      if (kind === 'hidden' || !visible(x)) { if (setsNew(x)) return false; continue; }
      return false;
    }
    return true;
  }
  var BOXES = { checkbox: 1, radio: 1, submit: 1, button: 1, image: 1, reset: 1 };
  var NEW_VALUE = /(^|[^a-z])(new|confirm|change|update|repeat|retype)([^a-z]|$)/i;
  function setsNew(el) {
    var label = el.labels && el.labels.length ? el.labels[0].textContent : '';
    return NEW_VALUE.test([el.name, el.id, el.getAttribute('placeholder'), el.getAttribute('aria-label'), el.getAttribute('autocomplete'), label].join(' '));
  }
  // What a button reads as, as a person sees it. Image submitters (`<input type="image">`) use their accessible label
  // or `alt` text only (never `value`, which browsers don't display on image buttons).
  function nameOf(b) {
    var isImg = false;
    try {
      if (nativeForm) isImg = !!nativeForm(7, b);
      else isImg = !!(b && b.tagName === 'INPUT' && inpTypeOf && asciiLower(String(inpTypeOf(b) || '').trim()) === 'image');
    } catch (e) { isImg = false; }
    var aria = attrOf ? attrOf(b, 'aria-label') : b.getAttribute('aria-label');
    var alt = attrOf ? attrOf(b, 'alt') : b.getAttribute('alt');
    var name = aria || (b.tagName === 'INPUT' ? (isImg ? alt : b.value) : b.textContent) || '';
    return String(name).replace(/\s+/g, ' ').trim().slice(0, 80);
  }
  function isSubmitControl(b) {
    if (!b || b.nodeType !== 1) return false;
    if (nativeForm) {
      try { return !!nativeForm(3, b); } catch (e) { return false; }
    }
    try {
      if (!elTagNameOf) return false;
      var tag = elTagNameOf(b);
      if (tag === 'BUTTON') return !!btnTypeOf && asciiLower(String(btnTypeOf(b) || '').trim()) === 'submit';
      if (tag === 'INPUT') {
        if (!inpTypeOf) return false;
        var tp = asciiLower(String(inpTypeOf(b) || '').trim());
        return tp === 'submit' || tp === 'image';
      }
      return false;
    } catch (e) { return false; }
  }
  // A button that only signs in or moves to the next step: Dew presses it for Dew Agent. Any other ("Delete my account",
  // "Update email", "Create account") is left to Dew Agent's own click, which Dew's checks see first.
  // "Sign in to delete your account" is a sign-in that does more.
  var NOT_ONLY_SIGN_IN = /\b(delete|close|remove|deactivate|cancel|pay|buy|purchase|order|transfer|send|change|update|reset|disable|turn off|unsubscribe|confirm)\b/i;
  var SIGN_IN_BUTTON = /^(?:(?:sign|log)\s?(?:in|on)(?: (?:to|with) [^,.;:!?]{1,30})?|login|continue(?: with (?:email|password))?|next|submit|verify|go|ok|enter|→|›)$/i;
  // Dew Agent's sign-in sends the form it filled, as its own submit button would (a click, so a page listening for the
  // button's click hears it too), a moment after the fill so the page's own handlers have taken the values in. Not
  // sent: no form, no enabled submit button, or one that does more than sign in (`button` says which).
  // The form's submit button in exact DOM tree order (including `<input type="image">` and external `form="..."`),
  // and whether Dew would press it (`ok`), without pressing it.
  function findSubmitButton(form, allowDisabled) {
    if (!form) return null;
    var list = queryFormRoot(form, 'button,input');
    if (!list) return null;
    var len = listLength(list);
    for (var i = 0; i < len; i++) {
      var b = list[i];
      if (!isSubmitControl(b) || !b.isConnected || b.ownerDocument !== document ||
          formOf(b) !== form || !visible(b)) continue;
      if (!allowDisabled) {
        if (!isDisabled(b)) return b;
      } else {
        var nm = nameOf(b);
        if (SIGN_IN_BUTTON.test(nm) && !NOT_ONLY_SIGN_IN.test(nm)) return b;
      }
    }
    return null;
  }
  function sendCheck(el) {
    var form = formOf(el);
    if (!form) return { ok: false, button: null, name: null };
    var button = findSubmitButton(form, false);
    if (!button) return { ok: false, button: null, name: null };
    var name = nameOf(button);
    return { ok: SIGN_IN_BUTTON.test(name) && !NOT_ONLY_SIGN_IN.test(name), button: button, name: name };
  }
  function codeRunStillValid(rootCodeEl, snap, origForm, expectedCodeLen) {
    if (!rootCodeEl || !rootCodeEl.isConnected || rootCodeEl.ownerDocument !== document ||
        formOf(rootCodeEl) !== origForm || !isCode(rootCodeEl)) return false;
    if (!snap || !snap.length) return false;
    var wantLen = (typeof expectedCodeLen === 'number' && expectedCodeLen > 0) ? expectedCodeLen : snap.length;
    if (snap.length === 1 && wantLen > 1 &&
        rootCodeEl.maxLength >= 0 && rootCodeEl.maxLength < wantLen) return false;
    var liveRun = codeBoxes(rootCodeEl, wantLen);
    if (liveRun.length !== snap.length) return false;
    var isSplitRun = snap.length > 1;
    for (var i = 0; i < snap.length; i++) {
      var b = snap[i];
      if (liveRun[i] !== b || !isValidCodeBox(b, origForm, isSplitRun)) return false;
    }
    return true;
  }
  function send(el, opts) {
    var origForm = formOf(el);
    var check = sendCheck(el);
    if (!check.ok) {
      var changed = false;
      if (opts) {
        if (opts.expectedForm !== undefined && origForm !== opts.expectedForm) changed = true;
        if (opts.expectedButton) {
          if (check.button) changed = true;
          else if (!origForm || !opts.expectedButton.isConnected || opts.expectedButton.ownerDocument !== document ||
                   formOf(opts.expectedButton) !== origForm || !isSubmitControl(opts.expectedButton) ||
                   !visible(opts.expectedButton) || !opts.expectedDest ||
                   submitDestination(origForm, opts.expectedButton) !== opts.expectedDest) {
            changed = true;
          } else {
            var expNm = nameOf(opts.expectedButton);
            if (!SIGN_IN_BUTTON.test(expNm) || NOT_ONLY_SIGN_IN.test(expNm)) changed = true;
          }
        } else if (opts.expectedAnyButton) {
          if (check.button && check.button !== opts.expectedAnyButton) changed = true;
        } else if (check.button) {
          changed = true;
        }
      }
      return { sent: false, pending: false, button: changed ? null : check.name, changed: changed };
    }
    var button = check.button, sendGen = streamGen;
    var origDest = submitDestination(origForm, button);
    if (!origDest) {
      return { sent: false, pending: false, button: null, changed: true };
    }
    if (opts && opts.expectedForm !== undefined && origForm !== opts.expectedForm) {
      return { sent: false, pending: false, button: null, changed: true };
    }
    if (opts && opts.expectedButton !== undefined && (!opts.expectedButton || button !== opts.expectedButton)) {
      return { sent: false, pending: false, button: null, changed: true };
    }
    if (opts && opts.expectedDest !== undefined && (!opts.expectedDest || origDest !== opts.expectedDest)) {
      return { sent: false, pending: false, button: null, changed: true };
    }
    cancelPendingSubmit();
    var userEl = opts && opts.user ? opts.user : null;
    var passEl = opts && opts.pass ? opts.pass : null;
    var origPassType = opts && opts.origPassType ? opts.origPassType : null;
    var inlineCodeEl = opts && opts.codeEl ? opts.codeEl : null;
    var isCodeStep = !!(opts && opts.isCodeStep);
    var codeBoxesSnap = opts && opts.codeBoxes ? opts.codeBoxes : null;
    var codeLen = opts && typeof opts.codeLen === 'number' ? opts.codeLen : 0;
    var notExpired = opts && typeof opts.notExpired === 'function' ? opts.notExpired : null;
    var done = opts && typeof opts.onSubmitDone === 'function' ? opts.onSubmitDone : null;
    var settled = false;
    var cancel = null;
    var resolve = function (didClick, formChanged) {
      if (settled) return;
      settled = true;
      if (activeSubmitCancel === cancel) activeSubmitCancel = null;
      if (typeof done === 'function') { try { done(!!didClick, !!formChanged); } catch (e) {} }
    };
    cancel = function () { resolve(false, true); };
    activeSubmitCancel = cancel;
    submitTimer = setTimer(window, function () {
      submitTimer = null;
      if (activeSubmitCancel === cancel) activeSubmitCancel = null;
      var clicked = false;
      try {
        var canClick = function () {
          if (sendGen !== streamGen || !canaryIntact() || (streamDocEl && document.documentElement !== streamDocEl)) return false;
          if (!button.isConnected || button.ownerDocument !== document || isDisabled(button) || !visible(button) ||
              formOf(button) !== origForm || !isSubmitControl(button)) return false;
          if (findSubmitButton(origForm, false) !== button) return false;
          var liveDest = submitDestination(origForm, button);
          if (!liveDest || liveDest !== origDest) return false;
          var liveName = nameOf(button);
          if (!SIGN_IN_BUTTON.test(liveName) || NOT_ONLY_SIGN_IN.test(liveName)) return false;
          if (isCodeStep) {
            if (!codeRunStillValid(el, codeBoxesSnap, origForm, codeLen)) return false;
            if (NOT_SIGN_IN_STEP.test(wordsAround(el))) return false;
            var liveStepKind = codeKind(el);
            if (liveStepKind === 'phone' || liveStepKind === 'email') return false;
            if (origForm && !onlyFields(codeBoxesSnap)) return false;
          } else {
            if (userEl && (!isValidLoginUser(userEl) || formOf(userEl) !== origForm)) return false;
            if (passEl && (!isValidLoginPass(passEl) || formOf(passEl) !== origForm ||
                (origPassType === 'current-password' && typeOf(passEl) !== 'current-password'))) return false;
            if (!loginOnly(userEl, passEl)) return false;
            if (inlineCodeEl) {
              if (!codeRunStillValid(inlineCodeEl, codeBoxesSnap, origForm, codeLen)) return false;
              if (NOT_SIGN_IN_STEP.test(wordsAround(inlineCodeEl))) return false;
              var liveInlineKind = codeKind(inlineCodeEl);
              if (liveInlineKind === 'phone' || liveInlineKind === 'email') return false;
            } else if (origForm && findCode(origForm)) {
              return false;
            }
          }
          // Check native monotonic deadline and document stream LAST, immediately before native activation.
          if (sendGen !== streamGen || !canaryIntact() || (streamDocEl && document.documentElement !== streamDocEl)) return false;
          if (notExpired && !notExpired()) return false;
          return true;
        };
        if (canClick()) {
          if (nativeForm) {
            clicked = !!nativeForm(2, button);
          } else if (htmlClick) {
            htmlClick(button);
            clicked = true;
          }
        }
      } catch (e) {} finally {
        resolve(clicked, !clicked);
      }
    }, 120);
    return done ? { sent: false, pending: true, button: check.name, changed: false } : { sent: true, pending: false, button: check.name, changed: false };
  }
  function handle(p, topAgent, notExpired, onSubmitDone) {
    if (!p || ((p.token === '' || p.token !== token) && !topAgent)) return;
    if (p.action === 'fill') {
      if (p.agent === true) return agentFill(p, notExpired, onSubmitDone);
      if (typeof p.code === 'string') return personCode(p.code, p.expectedFieldId, p.fromFocus, notExpired);
      return fill(p.username, p.password, false, undefined, p.expectedFieldId, notExpired, null, p.fromFocus);
    }
    else if (p.action === 'list') {
      if (typeof p.seq === 'number' && p.seq !== listSeq) return;
      if (p.showing && (lastFocusGen !== streamGen || !focusedEl || !focusedEl.isConnected || focusedEl.value !== '')) {
        listShowing = false; highlighted = false; focusSent = false; unfollow();
        postHide();
        return;
      }
      listShowing = !!p.showing; highlighted = !!p.highlighted;
      if (!listShowing) focusSent = false;
      follow();
    }
  }
  // The list hangs under the field where it was when posted, but a page can move the field with nothing scrolled or
  // resized: its stylesheet applies after it focused the field, a banner shows above it, its form animates in. While the
  // list shows, the field's place is looked at again at once and then whenever it moves or changes size (the detector's
  // `follow`: no timer, nothing while it stays put), and posted when it moved; a field no longer drawn hides the list.
  function follow() {
    unfollow();
    if (!listShowing || !focusedEl || !followField() || typeof fields.follow !== 'function') return;
    placeWatch = fields.follow(focusedEl, followField);
  }
  function unfollow() {
    if (placeWatch) placeWatch.stop();
    placeWatch = null;
  }
  function followField() {
    var el = focusedEl;
    if (!listShowing || !el) return false;
    var r = rectOf(el), was = postedRect;
    if (!el.isConnected || (r.width === 0 && r.height === 0)) {
      listShowing = false; unfollow();
      postHide();
      return false;
    }
    if (!was || Math.abs(r.x - was.x) >= 1 || Math.abs(r.y - was.y) >= 1 || Math.abs(r.width - was.width) >= 1 || Math.abs(r.height - was.height) >= 1) postFocus(el, 'preserve');
    return true;
  }
  function pointerEligible(el) {
    var live = deepActiveElement();
    if (live === el) return true;
    return isTop && (!live || live === document.body || live === document.documentElement);
  }
  function onDocFocusIn(e) {
    focusSeq++;
    drainMutations();
    var t = eventTarget(e);
    if (t && t.ownerDocument && t.ownerDocument !== document) return;
    watchShadowRoot(t, false);
    if (activeManualFill) {
      if (isApprovedManualFocusTarget(t)) {
        if (t && t.tagName === 'INPUT') {
          if (activeCodeBoxes && hasItem(activeCodeBoxes, t) && codeInputs && wsAdd) wsAdd(codeInputs, t);
          attachInputWatch(t);
        }
        return;
      }
      selectionGen++;
    }
    clearUnfocusedPointer(t);
    var c = classify(t);
    // Not a login's field: a one-time-code box (never a username: the detector keeps them apart).
    // Report even when non-empty (`empty: false`) so the controller updates `lastFocusedField` and hides any prior picker.
    if (!c && isCode(t)) {
      noteSelection(t, formOf(t));
      watchCode(t);
      postFocus(t);
      return;
    }
    if (!c) return;
    noteSelection(t, formOf(t));
    watch(c);
    if (!c.list) { if (listShowing || focusSent) postHide(); return; }
    postFocus(t);
  }
  // A click on a login field shows the list too: the field may already be focused (list dismissed with ⎋), or the
  // page may not have focus yet so focus events come late / never.
  function onDocPointerDown(e) {
    focusSeq++;
    drainMutations();
    var t = eventTarget(e);
    if (t && t.ownerDocument && t.ownerDocument !== document) return;
    watchShadowRoot(t, false);
    if (activeManualFill) {
      if (isApprovedManualFocusTarget(t)) return;
      selectionGen++;
    }
    clearUnfocusedPointer(t);
    var c = classify(t);
    if (!c && isCode(t)) {
      var box = t, codeGen = streamGen, codeSeq = focusSeq;
      setTimer(window, function () {
        if (codeGen === streamGen && codeSeq === focusSeq &&
            box.isConnected && box.ownerDocument === document && box.value === '' &&
            pointerEligible(box) && isCode(box)) {
          noteSelection(box, formOf(box));
          watchCode(box);
          postFocus(box, true);
        }
      }, 0);
      return;
    }
    if (!c || !c.list) return;
    var el = t, gen = streamGen, seq = focusSeq;
    setTimer(window, function () {
      if (gen === streamGen && seq === focusSeq &&
          el.isConnected && el.ownerDocument === document && el.value === '' &&
          pointerEligible(el)) {
        var c2 = classify(el);
        if (!c2 || !c2.list) return;
        noteSelection(el, formOf(el));
        watch(c2);
        postFocus(el, true);
      }
    }, 0);
  }
  function onDocSubmit(e) { capture(e.target); }
  function onDocClick(e) {
    var t = eventTarget(e);
    var b = t && t.closest ? t.closest('button,input[type=submit],input[type=image],[role=button]') : null;
    if (!b) return;
    var form = formOf(b);
    // A username-only step is sent by a button in the username's own form (or, form-less, outside any form): another
    // form's button (a search) must not record its text as the username.
    var userStep = watchedUser && watchedUser.value && !watchedPass && !watchedNew &&
      (form ? formOf(watchedUser) === form : !formOf(watchedUser));
    var formHasPass = false;
    if (form) {
      var fControls = allFormControls(form);
      for (var fi = 0; fi < fControls.length; fi++) {
        if (fControls[fi].tagName === 'INPUT' && isPass(fControls[fi])) { formHasPass = true; break; }
      }
    }
    if (formHasPass ||
        (watchedPass && watchedPass.value) || (watchedNew && watchedNew.value) || userStep) {
      var clickGen = streamGen;
      setTimer(window, function () { if (clickGen === streamGen) capture(form); }, 0);
    }
  }
  function onWinPageHide() {
    capture();
    streamGen++;
    focusSeq++;
    listSeq++;
    selectionGen++;
    lastSelectedEl = null;
    lastSelectedForm = null;
    if (scrollTimer !== null) { clearTimer(window, scrollTimer); scrollTimer = null; }
    cancelPendingSubmit();
    var oldToken = token;
    var hadState = !!oldToken && (streamPosted || announced || listShowing || focusSent);
    listShowing = false;
    highlighted = false;
    unfollow();
    postedRect = null;
    focusSent = false;
    lastFocusGen = -1;
    lastFocusEl = null;
    focusedEl = null;
    focusedMeta = null;
    reportedMeta = null;
    announced = false;
    streamPosted = false;
    streamDocEl = null;
    clearWatchedRoots();
    token = safeToken();
    agentStream = safeToken();
    armCanary();
    if (hadState) post({ __proto__: null, type: 'reset', token: oldToken });
  }
  function onWinPageShow(e) {
    if (!e || !e.persisted) return;
    streamGen++;
    focusSeq++;
    listSeq++;
    selectionGen++;
    lastSelectedEl = null;
    lastSelectedForm = null;
    listShowing = false;
    highlighted = false;
    unfollow();
    postedRect = null;
    focusSent = false;
    lastFocusGen = -1;
    lastFocusEl = null;
    focusedEl = null;
    focusedMeta = null;
    reportedMeta = null;
    announced = false;
    streamPosted = false;
    streamDocEl = null;
    clearWatchedRoots();
    token = safeToken();
    agentStream = safeToken();
    armCanary();
    if (watchedPass && !watchedPass.isConnected) watchedPass = null;
    if (watchedNew && !watchedNew.isConnected) watchedNew = null;
    if (watchedUser && !watchedUser.isConnected) watchedUser = null;
    if (watchedCode && !watchedCode.isConnected) watchedCode = null;
    if (watchedPass) watchShadowRoot(watchedPass, true);
    if (watchedNew) watchShadowRoot(watchedNew, true);
    if (watchedUser) watchShadowRoot(watchedUser, true);
    if (watchedCode) watchShadowRoot(watchedCode, true);
    syncActiveShadowObservers();
    if (watchedPass || watchedNew || watchedUser) {
      announce();
      if (NATIVE) settleTypeWatch();
      if (watchHandle) watchHandle.wake();
    } else if (watchedCode) {
      if (NATIVE) settleTypeWatch();
      if (watchHandle) watchHandle.wake();
    } else if (hasAnyPasswordInput()) {
      var first = firstLoginPassword();
      if (first) watch(first);
    }
  }
  var scrollTimer = null;
  function reposition() {
    if (!listShowing) return;
    listShowing = false; unfollow();
    postHide();
    if (scrollTimer !== null) clearTimer(window, scrollTimer);
    var gen = streamGen;
    scrollTimer = setTimer(window, function () {
      scrollTimer = null;
      if (gen !== streamGen) return;
      var el = deepActiveElement();
      if ((el === watchedUser || el === watchedPass || (el === watchedCode && isCode(el))) && el.value === '') postFocus(el);
    }, 300);
  }
  function onWinMessage(e) {
    var d = e.data;
    if (!d || typeof d !== 'object') return;
    var o = d.__dewPwOffset;
    if (!o || typeof o.token !== 'string' || !/^[a-z0-9]{8,32}$/.test(o.token) || !isFinite(o.x) || !isFinite(o.y)) return;
    var frames = document.querySelectorAll('iframe,frame');
    for (var i = 0; i < frames.length; i++) {
      if (frames[i].contentWindow !== e.source) continue;
      var r = frames[i].getBoundingClientRect();
      var next = { token: o.token, x: o.x + r.left + frames[i].clientLeft, y: o.y + r.top + frames[i].clientTop };
      if (isTop) post({ __proto__: null, type: 'offset', token: o.token, x: next.x, y: next.y });
      else { try { window.parent.postMessage({ __dewPwOffset: next }, '*'); } catch (err) {} }
      break;
    }
  }
  function bindListeners() {
    addEvent(document, 'focusin', onDocFocusIn, true);
    addEvent(document, 'pointerdown', onDocPointerDown, true);
    addEvent(document, 'submit', onDocSubmit, true);
    addEvent(document, 'click', onDocClick, true);
    addEvent(window, 'blur', onWinBlur);
    addEvent(window, 'pagehide', onWinPageHide);
    addEvent(window, 'pageshow', onWinPageShow);
    addEvent(window, 'scroll', reposition, true);
    addEvent(window, 'resize', reposition);
    addEvent(window, 'message', onWinMessage);
    armCanary();
  }
  bindListeners();
  // A password box that isn't a login's (a card's security code) is looked at again at most every 2 s, so a page that
  // keeps changing its DOM doesn't re-run the detector on every mutation.
  var notLogin = TypeSeen ? new TypeSeen() : null;
  function hasAnyPasswordInput() {
    if (document.querySelector('input[type=password]')) return true;
    for (var ai = 0; ai < activeShadowObs.length; ai++) {
      var ar = activeShadowObs[ai].root;
      if (isOwnShadowRoot(ar) && ar.querySelector && ar.querySelector('input[type=password]')) return true;
    }
    for (var i = 0; i < watchedRootList.length; i++) {
      var r = unwrapWeak(watchedRootList[i]);
      if (isOwnShadowRoot(r) && r.querySelector && r.querySelector('input[type=password]')) return true;
    }
    return false;
  }
  function firstLoginPassword() {
    if ((watchedPass && watchedPass.isConnected) || (watchedNew && watchedNew.isConnected) ||
        (watchedUser && watchedUser.isConnected) ||
        (watchedCode && watchedCode.isConnected && deepActiveElement() === watchedCode)) return null;
    var all = Array.prototype.slice.call(document.querySelectorAll('input[type=password]'));
    var seenRoots = [];
    var scanShadowList = function (list, weak) {
      for (var ri = 0; ri < list.length; ri++) {
        var r = weak ? unwrapWeak(list[ri]) : list[ri].root;
        if (!isOwnShadowRoot(r) || !r.querySelectorAll || hasItem(seenRoots, r)) continue;
        seenRoots[seenRoots.length] = r;
        var sr = r.querySelectorAll('input[type=password]');
        for (var si = 0; si < sr.length; si++) all[all.length] = sr[si];
      }
    };
    scanShadowList(activeShadowObs, false);
    scanShadowList(watchedRootList, true);
    all = all.filter(visible);
    var now = Date.now();
    for (var i = 0; i < all.length; i++) {
      if (notLogin && mapHas && seenRound && mapHas(notLogin, all[i]) && now - seenRound(notLogin, all[i]) < 2000) continue;
      var c = classify(all[i]);
      if (c) return c;
      if (notLogin && markSeen) markSeen(notLogin, all[i], now);
    }
    return null;
  }
  // The page's changes come from the detector's shared watch (one for this script and the address / card one).
  // Without the native path (design B), this script is always eager: the watch hands it every change at once, with no
  // rest, as its own observer did. A sign-in drawn late lights the key button as soon as it appears, even for a moment,
  // and a form taken away counts as sent straight away, whether the person or the page filled it in. On the native path
  // it is eager only as `nativeEager` says, with K1 and K2 below; the engine's wakes find the rest, except the two
  // accepted misses in docs/engine-cef-patches/pending/0026-COVERAGE.md (a sign-in the page fills and takes away
  // before the wake runs).
  function changed(records) {
    var passDetached = !!(watchedPass && !watchedPass.isConnected);
    var newDetached = !!(watchedNew && !watchedNew.isConnected);
    var userDetached = !!(watchedUser && !watchedUser.isConnected);
    var gone = passDetached || newDetached || (userDetached && !watchedPass && !watchedNew);
    if (gone) capture();
    if (watchedPass && (passDetached || wasRemovedInRecords(records, watchedPass))) { retireBinding(watchedPass); watchedPass = null; }
    if (watchedNew && (newDetached || wasRemovedInRecords(records, watchedNew))) { retireBinding(watchedNew); watchedNew = null; }
    if (watchedUser && (userDetached || wasRemovedInRecords(records, watchedUser))) { retireBinding(watchedUser); watchedUser = null; }
    if (watchedCode && (!watchedCode.isConnected || wasRemovedInRecords(records, watchedCode))) { retireBinding(watchedCode); watchedCode = null; }
    if (reportedMeta && reportedMeta.el && (!reportedMeta.el.isConnected || wasRemovedInRecords(records, reportedMeta.el))) {
      retireBinding(reportedMeta.el);
      reportedMeta = null;
      announced = false;
    } else if (reportedMeta && reportedMeta.pairedPass &&
               (!reportedMeta.pairedPass.isConnected || wasRemovedInRecords(records, reportedMeta.pairedPass))) {
      reportedMeta.pairedDetached = true;
      var rb = lookupBinding(reportedMeta.el);
      if (rb) rb.pairedDetached = true;
    }
    if (focusedMeta && focusedMeta.el && (!focusedMeta.el.isConnected || wasRemovedInRecords(records, focusedMeta.el))) {
      retireBinding(focusedMeta.el);
      focusedMeta = null;
      focusedEl = null;
      lastFocusEl = null;
      lastSelectedEl = null;
      lastSelectedForm = null;
      selectionGen++;
      focusSent = false;
      listShowing = false;
      unfollow();
      listSeq++;
      post({ __proto__: null, type: 'blur', token: token, seq: listSeq, detached: true });
    } else if (focusedMeta && focusedMeta.pairedPass &&
               (!focusedMeta.pairedPass.isConnected || wasRemovedInRecords(records, focusedMeta.pairedPass))) {
      focusedMeta.pairedDetached = true;
      var fb = lookupBinding(focusedMeta.el);
      if (fb) fb.pairedDetached = true;
    }
    if (!watchedPass && !watchedNew && hasAnyPasswordInput()) {
      if (watchedUser && watchedUser.isConnected) {
        var cu = classify(watchedUser);
        if (cu && (cu.pass || cu.fresh)) watch(cu);
      } else {
        var c = firstLoginPassword();
        if (c) watch(c);
      }
    }
    settleShadowObservers();
    if (NATIVE) settleTypeWatch(mayHaveNewInputs(records));
  }
  // Records with nothing added can't hold a new input box (the K1 watch's boxes are only looked up again otherwise).
  function mayHaveNewInputs(records) {
    if (!records || typeof records.length !== 'number' || typeof records === 'string') return true;
    for (var i = 0; i < records.length; i++) if (records[i] && records[i].addedNodes && records[i].addedNodes.length) return true;
    return false;
  }
  // Native path. Eager while a field is watched (a form taken away after typing is saved at once) or while the frame
  // has a password box this script doesn't watch: a sign-in hidden now and shown later by style or class, or a box not
  // a login's yet, which Blink's signal never reports, is found at the page's next change. A page with no password box
  // never has the page-wide observer.
  function nativeEager() {
    return !!(watchedPass || watchedNew || watchedUser || watchedCode) || hasAnyPasswordInput();
  }
  // K1: a box that becomes a password box (no box added, so no signal), while no password is watched: looked at when
  // its type changes, not at the next change as before.
  // Each <input> is observed on its own, not the page with `subtree`: a subtree registration of any kind, even one
  // filtered to `type`, makes Blink put a transient registration on every node removed anywhere in the document
  // (MutationObserverRegistration::ObservedSubtreeNodeWillDetach), which costs a page that churns its DOM as much as the
  // page-wide childList observer the native path takes away. An input added
  // later comes with the engine's wake (or the eager observer's records), whose tick looks the inputs up again here.
  var typeObserver = null, typeObserving = false, typeRound = 0, TYPE_OPTIONS = { attributes: true, attributeFilter: ['type'] };
  // Use a static snapshot query instead of a live HTMLCollection (`getElementsByTagName('input')`), which forces Blink
  // to invalidate its LiveNodeList cache on every DOM insertion/removal in the document.
  var queryInputs = document.querySelectorAll && uncall(document.querySelectorAll);
  function settleTypeWatch(lookAgain) {
    var want = !watchedPass && !watchedNew && document.readyState !== 'loading';
    if (!TypeObserver || !queryInputs || !typeSeen) return;
    if (want === typeObserving && (!want || lookAgain === false)) return;
    try {
      if (!typeObserver) typeObserver = new TypeObserver(function () { changed(); if (watchHandle) watchHandle.wake(); });
      if (!want) { disconnectType(typeObserver); typeObserving = false; typeRound++; return; }
      var inputs = queryInputs(document, 'input');
      for (var i = 0; i < inputs.length; i++) {
        var el = inputs[i];
        if (seenRound(typeSeen, el) === typeRound) continue;
        markSeen(typeSeen, el, typeRound);
        if (TYPE_WATCH_SKIP[String((attrOf ? attrOf(el, 'type') : el.getAttribute('type')) || '').toLowerCase()] === 1) continue;
        observeType(typeObserver, el, TYPE_OPTIONS);
      }
      typeObserving = true;
    } catch (e) {}
  }
  if (typeof fields.watch === 'function') {
    watchHandle = fields.watch({ tick: changed, eager: NATIVE ? nativeEager : function () { return true; } });
  }
  var scanFirst = function () { var first = firstLoginPassword(); if (first) watch(first); if (NATIVE) settleTypeWatch(); };
  if (document.readyState === 'loading') addEvent(document, 'DOMContentLoaded', scanFirst, { once: true });
  else if (window.__dewFieldsLateReason === 'focusin' || window.__dewFieldsLateReason === 'pointerdown' || window.__dewFieldsLateReason === 'keydown') {
    var initGen = streamGen;
    setTimer(window, function () { if (initGen === streamGen) scanFirst(); }, 0);
  }
  else scanFirst();
  function focusActive() {
    var el = deepActiveElement();
    if (el && el !== document.body && el !== document.documentElement) onDocFocusIn({ target: el });
  }
  function whenDocumentReady(fn) {
    var gen = streamGen, done = false;
    var onRS = function () {
      if (done || gen !== streamGen) { removeEvent(document, 'readystatechange', onRS); return; }
      if (document.readyState !== 'loading') onReady();
    };
    var onReady = function () {
      if (done || gen !== streamGen) return;
      done = true;
      removeEvent(document, 'readystatechange', onRS);
      fn();
    };
    addEvent(document, 'DOMContentLoaded', onReady, { once: true });
    addEvent(document, 'readystatechange', onRS);
    setTimer(window, function () {
      if (done || gen !== streamGen) return;
      if (document.readyState !== 'loading') { onReady(); return; }
      if (document.documentElement) fn();
    }, 100);
  }
  function rebind() {
    streamGen++;
    focusSeq++;
    listSeq++;
    selectionGen++;
    lastSelectedEl = null;
    lastSelectedForm = null;
    var gone = (watchedPass && !watchedPass.isConnected) || (watchedNew && !watchedNew.isConnected) ||
               (watchedUser && !watchedUser.isConnected && !watchedPass && !watchedNew);
    if (gone) { try { capture(null, true); } catch (e) {} }
    var oldToken = token;
    var hadState = !!oldToken && (streamPosted || announced || listShowing || focusSent);
    token = safeToken();
    agentStream = safeToken();
    if (scrollTimer !== null) { clearTimer(window, scrollTimer); scrollTimer = null; }
    cancelPendingSubmit();
    listShowing = false;
    highlighted = false;
    unfollow();
    postedRect = null;
    focusSent = false;
    streamPosted = false;
    streamDocEl = null;
    lastFocusGen = -1;
    lastFocusEl = null;
    watchedUser = null;
    watchedPass = null;
    watchedNew = null;
    watchedCode = null;
    focusedEl = null;
    focusedMeta = null;
    reportedMeta = null;
    announced = false;
    lastPosted = null;
    if (NativeWeakSet) { watchedInputs = new NativeWeakSet(); codeInputs = new NativeWeakSet(); }
    clearWatchedRoots();
    if (TypeSeen) { notLogin = new TypeSeen(); fieldBindings = new TypeSeen(); }
    fbEls = []; fbMeta = [];
    if (typeObserver) { try { disconnectType(typeObserver); } catch (e) {} }
    typeObserving = false;
    typeRound++;
    bindListeners();
    if (hadState) post({ __proto__: null, type: 'reset', token: oldToken }, true);
    if (document.readyState === 'loading') {
      whenDocumentReady(scanFirst);
    } else {
      scanFirst();
    }
    if (watchHandle) watchHandle.wake();
  }
  function currentAgentStream() {
    if (!isTop) return null;
    if (!canaryIntact()) rebind();
    if (!canaryIntact() || !document.documentElement) return null;
    if (!streamDocEl) streamDocEl = document.documentElement;
    return agentStream || null;
  }
  function dispatchPrimitive(action, targetOrigin, pageOrigin, reqToken, streamToken, username, password, code, showing, highlighted, seq, agent, codeOnly, expectedFieldId, fromFocus, notExpired, onSubmitDone) {
    if (typeof targetOrigin !== 'string' || targetOrigin !== ORIGIN) return null;
    if (action === 'fill') {
      if (typeof pageOrigin !== 'string' || pageOrigin !== topOrigin()) return null;
      if (!canaryIntact() || !document.documentElement || (streamDocEl && document.documentElement !== streamDocEl)) {
        rebind();
        return null;
      }
      if (typeof notExpired === 'function' && !notExpired()) return null;
    }
    var topAgent = isTop && action === 'fill' && agent === true &&
      typeof streamToken === 'string' && streamToken !== '' && streamToken === agentStream;
    var tokenMatch = !!(token && typeof reqToken === 'string' && reqToken !== '' && reqToken === token);
    if (!topAgent && !tokenMatch) return null;
    // Use syntax-level null-prototype literals (`{ __proto__: null }`), never calling page-modifiable `Object.create`.
    var q = { __proto__: null };
    q.action = action;
    q.targetOrigin = targetOrigin;
    if (typeof pageOrigin === 'string') q.pageOrigin = pageOrigin;
    q.token = typeof reqToken === 'string' ? reqToken : '';
    if (typeof streamToken === 'string') q.streamToken = streamToken;
    if (typeof username === 'string') q.username = username;
    if (typeof password === 'string') q.password = password;
    if (typeof code === 'string') q.code = code;
    if (typeof showing === 'boolean') q.showing = showing;
    if (typeof highlighted === 'boolean') q.highlighted = highlighted;
    if (typeof seq === 'number') q.seq = seq;
    if (agent === true) q.agent = true;
    if (codeOnly === true) q.codeOnly = true;
    if (typeof expectedFieldId === 'number' && expectedFieldId > 0) q.expectedFieldId = expectedFieldId;
    if (typeof fromFocus === 'boolean') q.fromFocus = fromFocus;
    var res = handle(q, topAgent, notExpired, typeof onSubmitDone === 'function' ? onSubmitDone : null);
    if (!res || typeof res !== 'object') return null;
    var safe = { __proto__: null };
    var KEYS = ['user', 'pass', 'submitted', 'submitPending', 'button', 'notLogin', 'needsAllow', 'cantSend', 'code', 'partialCode', 'codeKind', 'incomplete'];
    for (var i = 0; i < KEYS.length; i++) {
      var k = KEYS[i];
      if (res[k] !== undefined && res[k] !== null) safe[k] = res[k];
    }
    return safe;
  }
  function dispatchInternal(p) {
    if (!p) return null;
    return dispatchPrimitive(
      own(p, 'action'),
      own(p, 'targetOrigin'),
      own(p, 'pageOrigin'),
      own(p, 'token'),
      own(p, 'streamToken'),
      own(p, 'username'),
      own(p, 'password'),
      own(p, 'code'),
      own(p, 'showing'),
      own(p, 'highlighted'),
      own(p, 'seq'),
      own(p, 'agent'),
      own(p, 'codeOnly'),
      own(p, 'expectedFieldId'),
      own(p, 'fromFocus'),
      null,
      null
    );
  }
  function repostOffset() {
    if (isTop || !focusedEl || deepActiveElement() !== focusedEl || !token) return;
    try { window.parent.postMessage({ __dewPwOffset: { token: token, x: 0, y: 0 } }, '*'); } catch (e) {}
  }
  function setRand(fn) {
    if (typeof fn === 'function') nativeRand = fn;
    var hadToken = !!token;
    if (!token || (!streamPosted && !announced && !focusSent)) token = safeToken();
    if (!agentStream || (!streamPosted && !announced && !focusSent)) agentStream = safeToken();
    if (!canaryName) armCanary();
    if (!hadToken && token && document.readyState !== 'loading') scanFirst();
  }

  var api = {
    dispatch: dispatchInternal,
    agentStream: currentAgentStream,
    repostOffset: repostOffset
  };
  try {
    Object.freeze(api);
    Object.defineProperty(window, '__dewPasswords', {
      value: api,
      writable: false, enumerable: false, configurable: false
    });
  } catch (e) {}
  if (window.__dewPasswords !== api) return;
  return [
    api,
    rebind,
    focusActive,
    dispatchPrimitive,
    function () { return canaryIntact() && !!document.documentElement; },
    currentAgentStream,
    setRand,
    repostOffset
  ];
})();
"""#
  // swiftlint:enable line_length
}

/// A validated message from the content script. Bodies come from page main worlds and are untrusted: unknown types,
/// malformed tokens, oversized strings and non-finite numbers are rejected.
public enum PasswordsPageMessage: Equatable, Sendable {
  public enum Field: String, Sendable { case username, password, code }
  public enum Key: String, Sendable { case up, down, enter, escape }

  case fields(token: String, hasPassword: Bool, fieldId: Int? = nil)
  case focus(token: String, field: Field, rect: CGRect, devicePixelRatio: Double, empty: Bool, typedUsername: String, seq: Int?, fieldId: Int? = nil)
  case hide(token: String, seq: Int?)
  case blur(token: String, seq: Int?, detached: Bool = false)
  case reset(token: String)
  case key(token: String, key: Key)
  case submit(token: String, username: String, password: String)
  case username(token: String, username: String)
  case offset(token: String, x: Double, y: Double)

  public var token: String {
    switch self {
    case .fields(let t, _, _), .focus(let t, _, _, _, _, _, _, _), .hide(let t, _), .blur(let t, _, _), .reset(let t), .key(let t, _),
         .submit(let t, _, _), .username(let t, _), .offset(let t, _, _):
      return t
    }
  }

  static let maxBodyLength = 8192

  public static func decode(_ body: String) -> PasswordsPageMessage? {
    guard body.utf8.count <= maxBodyLength, let data = body.data(using: .utf8),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let type = object["type"] as? String, let token = object["token"] as? String, isToken(token) else { return nil }
    func string(_ key: String, max: Int) -> String? {
      guard let value = object[key] as? String, value.count <= max else { return nil }
      return value
    }
    func number(_ key: String, in range: ClosedRange<Double> = -100_000...100_000) -> Double? {
      guard let value = (object[key] as? NSNumber)?.doubleValue, value.isFinite, range.contains(value) else { return nil }
      return value
    }
    let seq = (object["seq"] as? NSNumber).flatMap { n -> Int? in
      let v = n.doubleValue
      return v.isFinite && v >= 0 && v <= Double(Int32.max) && v.rounded() == v ? Int(v) : nil
    }
    let fieldId = (object["fieldId"] as? NSNumber).flatMap { n -> Int? in
      let v = n.doubleValue
      return v.isFinite && v >= 1 && v <= Double(Int32.max) && v.rounded() == v ? Int(v) : nil
    }
    switch type {
    case "fields":
      return .fields(token: token, hasPassword: object["hasPassword"] as? Bool ?? false, fieldId: fieldId)
    case "focus":
      guard let field = (object["field"] as? String).flatMap(Field.init(rawValue:)),
            let rect = object["rect"] as? [String: Any],
            let x = (rect["x"] as? NSNumber)?.doubleValue, let y = (rect["y"] as? NSNumber)?.doubleValue,
            let width = (rect["width"] as? NSNumber)?.doubleValue, let height = (rect["height"] as? NSNumber)?.doubleValue,
            [x, y, width, height].allSatisfy({ $0.isFinite && abs($0) <= 100_000 }), width >= 0, height >= 0,
            let dpr = number("dpr", in: 0.25...16) else { return nil }
      return .focus(token: token, field: field, rect: CGRect(x: x, y: y, width: width, height: height), devicePixelRatio: dpr,
                    empty: object["empty"] as? Bool ?? true, typedUsername: string("typed", max: 256) ?? "", seq: seq, fieldId: fieldId)
    case "hide":
      return .hide(token: token, seq: seq)
    case "blur":
      return .blur(token: token, seq: seq, detached: object["detached"] as? Bool ?? false)
    case "reset":
      return .reset(token: token)
    case "key":
      guard let key = (object["key"] as? String).flatMap(Key.init(rawValue:)) else { return nil }
      return .key(token: token, key: key)
    case "submit":
      guard let username = string("username", max: 512), let password = string("password", max: 1024), !password.isEmpty else { return nil }
      return .submit(token: token, username: username, password: password)
    case "username":
      guard let username = string("username", max: 512), !username.isEmpty else { return nil }
      return .username(token: token, username: username)
    case "offset":
      guard let x = number("x"), let y = number("y") else { return nil }
      return .offset(token: token, x: x, y: y)
    default:
      return nil
    }
  }

  static func isToken(_ value: String) -> Bool {
    (8...32).contains(value.count) && value.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
  }
}
