import CoreGraphics
import Foundation

/// The address- and card-form content script, a sibling of the login-form one (`PasswordsPageScript`) on the same bridge:
/// injected at document start in every frame, no DOM added, every message carries the frame's random `token`. The app
/// answers privately to the exact registered frame via renderer IPC (`DEW_MSG_AUTOFILL_DISPATCH`, matching its frame
/// identifier, verified security origin, document-stream nonce, and token only — never broadcast via URL-matched JS or
/// relayed through another frame, so a card number for a payment provider's frame never passes through the shop's page).
/// The list's keys (↑ ↓ ⏎ ⎋) are the app's, from the person's own key presses: page script can't choose a row. Posts
/// `window.dew.postMessage("dew.autofill", json)`:
///
/// | type | when | fields |
/// |---|---|---|
/// | `focus` | an address or contact field of an address form, or a card field of a card form, is focused / emptied / the page scrolled / the field moved while the list shows | `kind`, `field`, `types` (the field types of its form section), `rect` (CSS px, frame viewport), `dpr`, `empty` |
/// | `hide` / `blur` | the field got text / lost focus | |
/// | `cardFrame` | the frame's card fields changed (it has some, or no longer has any): one card fill can reach several frames | `types` |
/// | `submit` | a form with an address or a card was submitted (submit, or a click on its button) | `kind`, `address` or `card` (number, name, expiry: never the security code) |
/// | `offset` | (top frame) position of a sub-frame's field in the page | `x`, `y` |
///
/// What each field is comes from the shared detector (`FieldDetector`, Chromium's public autofill patterns), this
/// script's prelude (run before it): this script has no field rules of its own. It is the one place
/// that turns the detector's answer into an address form (`analyze`): two or more kinds of address / contact field in the focused
/// field's form, and no login field (a sign-up form is the password manager's). Fills go to the focused field's section
/// only (shipping or billing), and set only empty fields (and the focused one). A card form is one with a card-number
/// field, or, in a sub-frame, any card field (the app still refuses fills into frames of another site); a card fill writes the expiry in the detector's `format` and never touches the security code (it gets the
/// focus).
public enum AutofillPageScript {
  public static let messageName = "dew.autofill"
  public static let scriptName = "dew-autofill"

  public static var userScript: UserScript { userScript(fieldsClick: FieldsClick.current) }

  /// The script as `DEW_FIELDS_CLICK` (`FieldsClick`) builds it; `always` is `script` itself.
  public static func userScript(fieldsClick: FieldsClick) -> UserScript {
    UserScript(name: scriptName, source: FieldsClick.autofillSource(fieldsClick, script), injectionTime: .documentStart, allFrames: true,
               prelude: FieldDetector.prelude)
  }

  /// JSON payload delivered privately to the target frame by the engine (`DEW_MSG_AUTOFILL_DISPATCH`).
  public static func dispatchJSON(_ payload: DispatchPayload) -> String {
    (try? String(data: JSONEncoder().encode(payload), encoding: .utf8)) ?? "{}"
  }

  /// JS evaluated in a frame to deliver `payload` (used by unit / WKWebView DOM tests without CEF frame IPC).
  public static func dispatchScript(_ payload: DispatchPayload) -> String {
    "window.__dewAutofill && window.__dewAutofill.dispatch(\(dispatchJSON(payload)));"
  }

  public struct DispatchPayload: Encodable, Equatable, Sendable {
    public enum Action: String, Encodable, Sendable { case fill, list }
    public var action: Action
    public var targetOrigin: String
    /// Fills only: the main-frame origin the app validated; refused when the top document has changed origin since.
    public var pageOrigin: String?
    public var token: String
    public var kind: AutofillKind?
    /// Fills only: per field type, the values to try (`AutofillValues`).
    public var values: [String: [String]]?
    public var showing: Bool?
    public var seq: Int?
    /// Private page-script input identifier captured at focus (before Touch ID) so a fill cannot land on another form.
    public var expectedFieldId: Int?
    /// True only when explicitly targeting a companion card frame (not the focused triggering frame).
    public var companion: Bool?
    /// Exact permitted destination field types approved for this fill (so backing values like `cc-name` for
    /// `cc-given-name` cannot fill unapproved sibling fields).
    public var allowedTypes: [String]?

    public static func fill(origin: String, pageOrigin: String, token: String, kind: AutofillKind, values: [String: [String]],
                            expectedFieldId: Int? = nil, companion: Bool? = nil, allowedTypes: [String]? = nil) -> Self {
      Self(action: .fill, targetOrigin: origin, pageOrigin: pageOrigin, token: token, kind: kind, values: values,
           expectedFieldId: expectedFieldId, companion: companion, allowedTypes: allowedTypes)
    }

    public static func list(origin: String, token: String, showing: Bool, seq: Int? = nil) -> Self {
      Self(action: .list, targetOrigin: origin, token: token, showing: showing, seq: seq)
    }
  }

  /// Renderer confirmation for a card autofill dispatch, separating target validity, applied writes, and unanswered
  /// renderer timeouts/disconnects after dispatch.
  public struct DispatchResult: Equatable, Sendable {
    public var accepted: Bool
    public var wrote: Bool
    public var unanswered: Bool

    public init(accepted: Bool, wrote: Bool, unanswered: Bool = false) {
      self.accepted = accepted
      self.wrote = wrote
      self.unanswered = unanswered
    }
  }

  /// The kind of entry a detected field takes (address and contact fields both take addresses).
  public static func kind(of type: FieldType) -> AutofillKind? {
    switch type.group {
    case .contact, .address: return .address
    case .card: return type == .ccCsc ? nil : .card
    default: return nil
    }
  }

  /// The shared detector, then this script, as one script (`userScript` carries the detector as its prelude instead,
  /// which a frame running the login script too evaluates once for both).
  public static let source = userScript.fullSource

  // swiftlint:disable line_length
  static let script = #"""
(function () {
  'use strict';
  if (window.__dewAutofill) return;
  var bridge = window.dew, D = window.__dewFields;
  if (!bridge || typeof bridge.postMessage !== 'function' || !D || D.version !== 1) return;
  var NAME = 'dew.autofill';
  // As in the login script: extensions' isolated worlds stay silent (fills only reach the page's main world).
  var otherWorld = null;
  function inOtherWorld() {
    if (otherWorld === null) {
      try { otherWorld = !!(window.chrome && chrome.runtime && chrome.runtime.id); } catch (e) { otherWorld = false; }
    }
    return otherWorld;
  }
  // Taken before any page script runs, and each body copied to a null-prototype literal: a page replacing
  // JSON.stringify, Object.create, or adding toJSON to Object.prototype, never sees a message or token.
  var stringify = JSON.stringify;
  var uncallEvent = Function.prototype.bind.bind(Function.prototype.call);
  var hasOwn = uncallEvent(Object.prototype.hasOwnProperty);
  function own(o, k) { return o && hasOwn(o, k) ? o[k] : undefined; }
  // Private native functions supplied by the renderer before line 1 executes (lexical args; never on window or any object).
  // Falls back to window.dew.postMessage + document_start captures only in WKWebView unit tests without the helper.
  var nativeRand = (typeof __dewNativeRand === 'function') ? __dewNativeRand : null;
  var nativePost = (typeof __dewNativePost === 'function') ? __dewNativePost : null;
  var nativeNorm = (typeof __dewNativeNorm === 'function') ? __dewNativeNorm : null;
  var nativeSet = (typeof __dewNativeSet === 'function') ? __dewNativeSet : null;
  var nativeFocus = (typeof __dewNativeFocus === 'function') ? __dewNativeFocus : null;
  var nativeVisibility = (typeof __dewNativeVisibility === 'function') ? __dewNativeVisibility : null;
  var strToLower = null, strNormalize = null;
  if (!nativeNorm) {
    try {
      strToLower = String.prototype.toLowerCase && uncallEvent(String.prototype.toLowerCase);
      strNormalize = String.prototype.normalize && uncallEvent(String.prototype.normalize);
    } catch (e) {}
  }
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
  var getRandomBytes = nativeCrypto && nativeCrypto.getRandomValues && uncallEvent(nativeCrypto.getRandomValues);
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
  var isTop = window.top === window;
  // This frame's HTML security origin (opaque sandboxed documents have window.origin === 'null' and are rejected).
  var ORIGIN = (typeof window.origin === 'string' && window.origin !== 'null') ? window.origin : '';
  if (!ORIGIN) return;
  var ancestors = location.ancestorOrigins;
  // The top document's origin, as this frame sees it now (a fill is refused once it has changed).
  function topOrigin() {
    if (isTop) return ORIGIN;
    var a = ancestors && ancestors.length ? ancestors[ancestors.length - 1] : null;
    if (a && a !== 'null') return a;
    try {
      var topO = window.top.origin;
      return typeof topO === 'string' && topO !== 'null' ? topO : null;
    } catch (e) { return null; }
  }
  var setInputVal = null, setTextareaVal = null, setSelectIdx = null;
  if (!nativeSet) {
    try {
      var setInputDesc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
      var setTextareaDesc = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value');
      var setSelectDesc = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'selectedIndex');
      setInputVal = setInputDesc && setInputDesc.set ? uncallEvent(setInputDesc.set) : null;
      setTextareaVal = setTextareaDesc && setTextareaDesc.set ? uncallEvent(setTextareaDesc.set) : null;
      setSelectIdx = setSelectDesc && setSelectDesc.set ? uncallEvent(setSelectDesc.set) : null;
    } catch (e) {}
  }
  var matchesNative = Element.prototype.matches && uncallEvent(Element.prototype.matches);
  function nativeGetter(proto, prop) {
    try {
      var d = proto && Object.getOwnPropertyDescriptor(proto, prop);
      return d && typeof d.get === 'function' ? uncallEvent(d.get) : null;
    } catch (e) { return null; }
  }
  var docActiveOf = nativeGetter(window.Document && Document.prototype, 'activeElement') ||
    nativeGetter(window.HTMLDocument && HTMLDocument.prototype, 'activeElement');
  var elShadowRootOf = nativeGetter(window.Element && Element.prototype, 'shadowRoot');
  var shadowActiveOf = nativeGetter(window.ShadowRoot && ShadowRoot.prototype, 'activeElement');
  var computedStyleOf = window.getComputedStyle && uncallEvent(window.getComputedStyle);
  var cssPropOf = window.CSSStyleDeclaration && CSSStyleDeclaration.prototype.getPropertyValue &&
    uncallEvent(CSSStyleDeclaration.prototype.getPropertyValue);
  function hasItem(list, target) {
    if (!list) return false;
    for (var i = 0; i < list.length; i++) if (list[i] === target) return true;
    return false;
  }
  var slice = Array.prototype.slice;
  // Which kind of saved entry a detector group takes.
  var KIND_OF_GROUP = { contact: 'address', address: 'address', card: 'card' };
  var SKIP_TYPES = { hidden: 1, submit: 1, button: 1, image: 1, reset: 1, checkbox: 1, radio: 1, file: 1, range: 1, color: 1,
                     date: 1, 'datetime-local': 1, time: 1, week: 1 };
  var attrOf = Element.prototype.getAttribute && Function.prototype.bind.bind(Function.prototype.call)(Element.prototype.getAttribute);
  var current = null, listShowing = false, lastPosted = null;
  var lastConnectedField = null;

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
  function usable(el) { return !!el && !isDisabled(el) && !el.readOnly && visible(el); }

  // --- The one place the detector's answer becomes a form to fill ----------------------------------------------------
  // The detector's fields of `el`'s form, by section: { sections: {name: {type: [elements]}}, address: bool }.
  // Sections stay apart only when they are two addresses (a type in more than one of them): a form whose name says
  // "shipping" and whose street doesn't is one address.
  function analyze(el) { return analyzeList(D.formFields(el)); }
  // Every classified field of this frame's document (the card fields a fill can reach here, and this frame's report).
  function analyzeDocument() { return analyzeList(D.classify(document)); }
  function analyzeList(list) {
    var kinds = {}, login = false, fields = [], card = false, formats = new Map();
    list.forEach(function (f) {
      if (f.group === 'login') { login = true; return; }
      if (!KIND_OF_GROUP[f.group] || !usable(f.element)) return;
      fields.push(f);
      if (f.format) formats.set(f.element, f.format);
      // A card form has a card number; in a sub-frame (a payment provider's field frames) any card field is one.
      if (f.group === 'card') { if (f.type === 'cc-number' || (!isTop && f.type !== 'cc-csc')) card = true; return; }
      (kinds[f.type] = kinds[f.type] || {})[f.section || ''] = 1;
    });
    var split = Object.keys(kinds).some(function (t) { return Object.keys(kinds[t]).length > 1; });
    // Card fields are one section of their own.
    var sections = { __proto__: null }, sectionOf = function (f) { return f.group === 'card' ? 'card' : split ? (f.section || '') : ''; };
    fields.forEach(function (f) {
      var secName = sectionOf(f);
      var s = sections[secName] || (sections[secName] = { __proto__: null });
      var arr = s[f.type] || (s[f.type] = []);
      arr.push(f.element);
    });
    var sectionByElement = new Map();
    var typeByElement = new Map();
    for (var fi = 0; fi < fields.length; fi++) {
      var ff = fields[fi];
      sectionByElement.set(ff.element, sectionOf(ff));
      typeByElement.set(ff.element, ff.type);
    }
    var cardTypes = [];
    var cardSec = sections.card || null;
    if (cardSec) {
      for (var ck in cardSec) {
        if (ck !== 'cc-csc') cardTypes[cardTypes.length] = ck;
      }
    }
    return { sections: sections, sectionOf: function (e) { return sectionByElement.has(e) ? sectionByElement.get(e) : null; },
             typeOf: function (e) { return typeByElement.has(e) ? typeByElement.get(e) : null; },
             formatOf: function (e) { return formats.get(e) || ''; }, address: !login && Object.keys(kinds).length >= 2, card: card,
             cardTypes: cardTypes };
  }
  function classify(el) {
    if (!el || el.tagName === 'SELECT') return null;
    if (el.tagName === 'INPUT' && SKIP_TYPES[String((attrOf ? attrOf(el, 'type') : el.getAttribute('type')) || '').toLowerCase()] === 1) return null;
    if (!usable(el)) return null;
    var list = D.formFields(el), f = null;
    for (var i = 0; i < list.length; i++) if (list[i].element === el) { f = list[i]; break; }
    var kind = f && f.type !== 'cc-csc' && KIND_OF_GROUP[f.group];
    if (!kind) return null;
    var info = analyzeList(list);
    return info[kind] ? { el: el, type: f.type, kind: kind, info: info } : null;
  }

  function isEmpty(el) {
    if (el.tagName === 'SELECT') return el.selectedIndex <= 0 || el.value === '';
    return el.value === '';
  }
  function rectOf(el) {
    var r = el.getBoundingClientRect();
    return { __proto__: null, x: r.left, y: r.top, width: r.width, height: r.height };
  }
  // The field types of the focused field's form section: a fill is sent the values those take, no others.
  function sectionTypes(el, kind, info) {
    var a = info || analyze(el), t = kind === 'card' ? a.sections.card : a.sections[a.sectionOf(el)];
    var out = [];
    if (t) {
      for (var k in t) {
        if (k !== 'cc-csc' && out.length < 40) out[out.length] = k;
      }
    }
    return out;
  }
  // Private per-(element, form, section, type) bindings: moving an input to another form or changing its section/type
  // allocates a fresh monotonic fieldId even if refocused during Touch ID.
  var NativeWeakMap = window.WeakMap, fieldBindings = NativeWeakMap ? new NativeWeakMap() : null, nextFieldId = 1;
  var wmGet = NativeWeakMap && uncallEvent(NativeWeakMap.prototype.get);
  var wmSet = NativeWeakMap && uncallEvent(NativeWeakMap.prototype.set);
  var wmDelete = NativeWeakMap && uncallEvent(NativeWeakMap.prototype.delete);
  var fbEls = [], fbMeta = [];
  function lookupBinding(el) {
    if (!el) return null;
    if (fieldBindings && wmGet) {
      try { return wmGet(fieldBindings, el) || null; } catch (e) {}
    }
    for (var i = 0; i < fbEls.length; i++) if (fbEls[i] === el) return fbMeta[i];
    return null;
  }
  function retireBinding(el) {
    if (!el) return;
    if (fieldBindings && wmDelete) {
      try { wmDelete(fieldBindings, el); } catch (e) {}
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
    if (fieldBindings && wmSet) {
      try { wmSet(fieldBindings, el, meta); return; } catch (e) {}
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
        var drop = keepE.length - 511;
        for (var k = drop; k < keepE.length; k++) { keepE[k - drop] = keepE[k]; keepM[k - drop] = keepM[k]; }
        keepE.length = 511;
        keepM.length = 511;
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
  function fieldIdFor(el, form, section, type) {
    if (!el) return 0;
    var prev = lookupBinding(el);
    if (prev && prev.form === form && prev.section === section && prev.type === type) return prev.id;
    var id = nextFieldId++;
    storeBinding(el, { id: id, form: form, section: section, type: type });
    return id;
  }
  var focusedOffset = false, posted = null, placeWatch = null, streamGen = 0, focusSent = false, focusSeq = 0, listSeq = 0, lastFocusGen = -1, streamPosted = false;
  var selectionGen = 0, lastSelectedEl = null, lastSelectedForm = null, lastSelectedSection = null, lastSelectedType = null;
  var internalFocusEl = null, activeFillPlan = null, activeFillCsc = null, activeFillFocused = null, activeFillForm = null, activeFillKind = null, activeFillSection = null, activeFillAllowed = null, watchHandle = null;
  var ShadowObserver = window.MutationObserver;
  var observeShadow = ShadowObserver && uncallEvent(ShadowObserver.prototype.observe);
  var disconnectShadow = ShadowObserver && uncallEvent(ShadowObserver.prototype.disconnect);
  var takeRecordsShadow = ShadowObserver && uncallEvent(ShadowObserver.prototype.takeRecords);
  var docHasFocus = window.Document && uncallEvent(Document.prototype.hasFocus);
  var currentShadowObs = [];
  function isApprovedFillFocusTarget(el) {
    if (!activeFillPlan || !el || el.nodeType !== 1) return false;
    if (el === internalFocusEl) return true;
    if (!el.isConnected || el.ownerDocument !== document || !usable(el)) return false;
    if ((el.form || null) !== activeFillForm) return false;
    var liveInfo = analyze(activeFillFocused || el);
    if (!liveInfo || !liveInfo[activeFillKind]) return false;
    var liveType = liveInfo.typeOf(el);
    var liveSec = liveInfo.sectionOf(el);
    for (var i = 0; i < activeFillPlan.length; i++) {
      var item = activeFillPlan[i];
      if (item.el !== el) continue;
      if (item.form !== activeFillForm) return false;
      if (activeFillAllowed && activeFillAllowed[item.type] !== 1) return false;
      return liveType === item.type && liveType !== 'cc-csc' && liveSec === activeFillSection;
    }
    // Card checkouts commonly auto-advance from expiry to a pre-existing security code box (focus-only, never written).
    if (activeFillKind === 'card' && hasItem(activeFillCsc, el) &&
        liveType === 'cc-csc' && liveSec === 'card') return true;
    return false;
  }
  function noteSelection(el, form, section, type) {
    if (el && el === internalFocusEl) return;
    if (el !== lastSelectedEl || form !== lastSelectedForm || section !== lastSelectedSection || type !== lastSelectedType) {
      selectionGen++;
      lastSelectedEl = el || null;
      lastSelectedForm = form || null;
      lastSelectedSection = section || null;
      lastSelectedType = type || null;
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
  function isOwnShadowRoot(r) {
    return !!(r && r.nodeType === 11 && r.ownerDocument === document &&
              r.host && r.host.isConnected && r.host.ownerDocument === document);
  }
  function onActiveShadowFocusIn(e) { onShadowFocusIn(e); }
  function onActiveShadowPointerDown(e) { onShadowPointerDown(e); }
  function syncCurrentShadowObservers(el) {
    for (var i = 0; i < currentShadowObs.length; i++) {
      var old = currentShadowObs[i];
      if (old.root) {
        removeEvent(old.root, 'focusin', onActiveShadowFocusIn, true);
        removeEvent(old.root, 'pointerdown', onActiveShadowPointerDown, true);
      }
      if (old.mo && disconnectShadow) { try { disconnectShadow(old.mo); } catch (e) {} }
    }
    currentShadowObs = [];
    if (!el || el.ownerDocument !== document) return;
    var cur = el;
    while (cur && cur.getRootNode) {
      var root = cur.getRootNode();
      if (!root || root === document || root.nodeType !== 11 || !root.host ||
          root.ownerDocument !== document || root.host.ownerDocument !== document) break;
      var mo = null;
      if (ShadowObserver && observeShadow && disconnectShadow) {
        try {
          mo = new ShadowObserver(function (records) { changed(records); });
          observeShadow(mo, root, { childList: true, subtree: true });
        } catch (e) { mo = null; }
      }
      addEvent(root, 'focusin', onActiveShadowFocusIn, true);
      addEvent(root, 'pointerdown', onActiveShadowPointerDown, true);
      currentShadowObs[currentShadowObs.length] = { root: root, mo: mo };
      cur = root.host;
    }
  }
  function drainMutations() {
    if (watchHandle && watchHandle.flush) watchHandle.flush();
    if (!takeRecordsShadow || !currentShadowObs.length) return;
    var snap = { __proto__: null, length: 0 };
    for (var si = 0; si < currentShadowObs.length; si++) snap[snap.length++] = currentShadowObs[si];
    for (var i = 0; i < snap.length; i++) {
      var mo = snap[i] && snap[i].mo;
      if (!mo) continue;
      var recs = null;
      try { recs = takeRecordsShadow(mo); } catch (e) { recs = null; }
      if (recs && recs.length) changed(recs);
    }
  }
  function postHide() {
    focusSent = false;
    listSeq++;
    post({ __proto__: null, type: 'hide', token: token, seq: listSeq });
  }
  function postFocus(c, info) {
    if (!c || !c.el || !c.el.isConnected || c.el.ownerDocument !== document || (c.el.form || null) !== c.form) return;
    if (!streamDocEl && document.documentElement) streamDocEl = document.documentElement;
    var empty = isEmpty(c.el);
    var r = rectOf(c.el);
    posted = { el: c.el, rect: r };
    focusedOffset = empty;
    focusSent = empty;
    streamPosted = true;
    lastFocusGen = streamGen;
    listSeq++;
    var fid = fieldIdFor(c.el, c.form, c.section, c.type);
    c.fieldId = fid;
    post({ __proto__: null, type: 'focus', token: token, kind: c.kind, field: c.type, fieldId: fid,
           types: sectionTypes(c.el, c.kind, info), rect: r,
           dpr: window.devicePixelRatio || 1, empty: empty, seq: listSeq });
    if (empty && !isTop) { try { window.parent.postMessage({ __dewAfOffset: { token: token, x: 0, y: 0 } }, '*'); } catch (e) {} }
  }
  var setTimer = uncallEvent(window.setTimeout), clearTimer = uncallEvent(window.clearTimeout);
  var addTargetListener = window.EventTarget && uncallEvent(window.EventTarget.prototype.addEventListener);
  var removeTargetListener = window.EventTarget && uncallEvent(window.EventTarget.prototype.removeEventListener);
  var dispatchEv = window.EventTarget && uncallEvent(window.EventTarget.prototype.dispatchEvent);
  var NativeEvent = window.Event;
  function addEvent(target, type, fn, opts) {
    if (addTargetListener) { try { addTargetListener(target, type, fn, opts); return; } catch (e) {} }
    target.addEventListener(type, fn, opts);
  }
  function removeEvent(target, type, fn, opts) {
    if (removeTargetListener) { try { removeTargetListener(target, type, fn, opts); return; } catch (e) {} }
    target.removeEventListener(type, fn, opts);
  }
  // Private document-stream canary: Document::open() erases document listeners even without patch 0058.
  var canaryName = '', canaryHit = false, streamDocEl = null;
  function onCanary() { canaryHit = true; }
  function armCanary() {
    if (canaryName) { try { removeEvent(document, canaryName, onCanary, true); } catch (e) {} }
    var r = safeToken();
    canaryName = r ? ('__dew_ac_' + r) : '';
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
  var NativeWeakSet = window.WeakSet, watchedInputs = NativeWeakSet ? new NativeWeakSet() : null;
  var watchedRoots = NativeWeakSet ? new NativeWeakSet() : null, watchedRootList = [];
  var wsHas = NativeWeakSet && uncallEvent(NativeWeakSet.prototype.has);
  var wsAdd = NativeWeakSet && uncallEvent(NativeWeakSet.prototype.add);
  var wsDelete = NativeWeakSet && uncallEvent(NativeWeakSet.prototype.delete);
  var NativeWeakRef = typeof window.WeakRef === 'function' ? window.WeakRef : null;
  var weakDeref = NativeWeakRef && NativeWeakRef.prototype && NativeWeakRef.prototype.deref && uncallEvent(NativeWeakRef.prototype.deref);
  function wrapWeak(obj) { return NativeWeakRef ? new NativeWeakRef(obj) : obj; }
  function unwrapWeak(ref) {
    if (!ref) return null;
    if (NativeWeakRef && weakDeref) { try { return weakDeref(ref) || null; } catch (e) { return null; } }
    return ref;
  }
  function onShadowFocusIn(e) {
    if (e === lastFocusEvent) return;
    var r = e && e.currentTarget;
    if (r && r.nodeType === 11 && !isOwnShadowRoot(r)) {
      removeEvent(r, 'focusin', onShadowFocusIn, true);
      removeEvent(r, 'pointerdown', onShadowPointerDown, true);
      removeEvent(r, 'focusin', onActiveShadowFocusIn, true);
      removeEvent(r, 'pointerdown', onActiveShadowPointerDown, true);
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
      removeEvent(r, 'focusin', onActiveShadowFocusIn, true);
      removeEvent(r, 'pointerdown', onActiveShadowPointerDown, true);
      if (watchedRoots && wsDelete) wsDelete(watchedRoots, r);
      return;
    }
    onDocPointerDown(e);
  }
  function watchShadowRoot(el) {
    var cur = el;
    while (cur && cur.getRootNode) {
      var root = cur.getRootNode();
      if (!root || root === document || root.nodeType !== 11 || !root.host ||
          root.ownerDocument !== document || root.host.ownerDocument !== document) break;
      if (watchedRoots && wsHas(watchedRoots, root)) {
        // Touch existing watched root (move to tail) so actively used shadow roots aren't evicted as oldest.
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
        var live = [];
        for (var i = 0; i < watchedRootList.length; i++) {
          var r = unwrapWeak(watchedRootList[i]);
          if (!r) continue;
          if (isOwnShadowRoot(r)) live[live.length] = watchedRootList[i];
          else {
            removeEvent(r, 'focusin', onShadowFocusIn, true);
            removeEvent(r, 'pointerdown', onShadowPointerDown, true);
            if (watchedRoots && wsDelete) wsDelete(watchedRoots, r);
          }
        }
        watchedRootList = live;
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
    watchedRootList = [];
    if (NativeWeakSet) watchedRoots = new NativeWeakSet();
  }
  function detachWatch(el) {
    if (!el) return;
    removeEvent(el, 'input', onWatchedInput);
    removeEvent(el, 'focusout', onWatchedFocusOut);
    if (watchedInputs && wsDelete) wsDelete(watchedInputs, el);
  }
  function onWatchedInput(e) {
    var el = e.currentTarget;
    if (!el || el.ownerDocument !== document) {
      detachWatch(el);
      return;
    }
    if (deepActiveElement() !== el || !current || current.el !== el) return;
    if (el.value === '') postFocus(current); else postHide();
  }
  function onWatchedFocusOut(e) {
    var el = e.currentTarget;
    if (!el || el.ownerDocument !== document) {
      detachWatch(el);
      return;
    }
    var dest = e && e.relatedTarget;
    var deepDest = deepFocusFrom(dest);
    if (activeFillPlan) {
      if (deepDest && (deepDest === internalFocusEl || isApprovedFillFocusTarget(deepDest))) return;
      selectionGen++;
    }
    // An in-page departure moves focus to another element in the page (non-null relatedTarget != el) or blurs while
    // the document still holds focus. Native picker / Touch-ID blur leaves the WebView (relatedTarget == null,
    // document.hasFocus() == false), preserving the focused binding for the pending fill.
    var hasDocFocus = false;
    if (docHasFocus) { try { hasDocFocus = !!docHasFocus(document); } catch (err) {} }
    var leftToPage = !!(dest && dest !== el) || hasDocFocus;
    focusSeq++;
    listSeq++;
    if (current && current.el === el) { focusedOffset = false; focusSent = false; unfollow(); }
    if (leftToPage) {
      listShowing = false;
      selectionGen++;
      retireBinding(el);
      if (current && current.el === el) {
        current = null;
        posted = null;
        syncCurrentShadowObservers(null);
      }
      if (lastSelectedEl === el) {
        lastSelectedEl = null;
        lastSelectedForm = null;
        lastSelectedSection = null;
        lastSelectedType = null;
      }
      post({ __proto__: null, type: 'blur', token: token, seq: listSeq, detached: true });
      return;
    }
    post({ __proto__: null, type: 'blur', token: token, seq: listSeq });
  }
  function watch(el) {
    if (!el) return;
    watchShadowRoot(el);
    if (watchedInputs && wsHas(watchedInputs, el)) return;
    if (watchedInputs) wsAdd(watchedInputs, el);
    addEvent(el, 'input', onWatchedInput);
    addEvent(el, 'focusout', onWatchedFocusOut);
  }
  function onFocus(el, later) {
    focusSeq++;
    drainMutations();
    if (el && el.ownerDocument && el.ownerDocument !== document) return;
    watchShadowRoot(el);
    if (activeFillPlan) {
      if (el && el === internalFocusEl) return;
      if (isApprovedFillFocusTarget(el)) {
        if (el && el.nodeType === 1 && /^(INPUT|TEXTAREA)$/.test(el.tagName)) watch(el);
        return;
      }
      selectionGen++;
    }
    if (!el || el.nodeType !== 1 || !/^(INPUT|TEXTAREA)$/.test(el.tagName)) return;
    var c = classify(el);
    if (!c) return;
    if (later) {
      var gen = streamGen, seq = focusSeq;
      setTimer(window, function () {
        if (gen !== streamGen || seq !== focusSeq || !el.isConnected || el.ownerDocument !== document ||
            !isEmpty(el) || deepActiveElement() !== el) return;
        var c2 = classify(el);
        if (!c2) return;
        var info2 = c2.info;
        var form2 = c2.el.form || null;
        var sec2 = info2 ? info2.sectionOf(c2.el) : null;
        noteSelection(c2.el, form2, sec2, c2.type);
        var fid2 = fieldIdFor(c2.el, form2, sec2, c2.type);
        c2 = {
          el: c2.el,
          type: c2.type,
          kind: c2.kind,
          form: form2,
          section: sec2,
          fieldId: fid2
        };
        lastConnectedField = c2.el;
        watch(el);
        current = c2;
        syncCurrentShadowObservers(el);
        if (watchHandle && watchHandle.wake) watchHandle.wake();
        postFocus(c2, info2);
      }, 0);
      return;
    }
    var info = c.info;
    var form = c.el.form || null;
    var sec = info ? info.sectionOf(c.el) : null;
    noteSelection(c.el, form, sec, c.type);
    var fid = fieldIdFor(c.el, form, sec, c.type);
    c = {
      el: c.el,
      type: c.type,
      kind: c.kind,
      form: form,
      section: sec,
      fieldId: fid
    };
    lastConnectedField = c.el;
    watch(el);
    current = c;
    syncCurrentShadowObservers(el);
    if (watchHandle && watchHandle.wake) watchHandle.wake();
    postFocus(c, info);
  }

  // --- Submits: what was typed, as an address ------------------------------------------------------------------------
  function text(el) {
    if (!el) return '';
    if (el.tagName === 'SELECT') {
      // A placeholder option ("Select…", no value) is no answer.
      var o = el.options[el.selectedIndex];
      if (!o || !o.value) return '';
      return String(o.text || o.value).trim();
    }
    return String(el.value || '').trim();
  }
  function first(byType, type) {
    var list = byType[type] || [];
    for (var i = 0; i < list.length; i++) { var v = text(list[i]); if (v) return v.slice(0, 256); }
    return '';
  }
  function join(parts, sep) { return parts.filter(Boolean).join(sep); }
  function collectAddress(t) {
    var name = first(t, 'name') || join([first(t, 'given-name'), first(t, 'additional-name'), first(t, 'family-name')], ' ');
    var line1 = first(t, 'address-line1') || join([first(t, 'house-number'), first(t, 'street-name')], ' ');
    var street = first(t, 'street-address') || join([line1, first(t, 'address-line2'), first(t, 'apartment'), first(t, 'address-line3')], '\n');
    var phone = first(t, 'tel') || join([first(t, 'tel-country-code'), first(t, 'tel-national') ||
      join([first(t, 'tel-area-code'), first(t, 'tel-local') || join([first(t, 'tel-local-prefix'), first(t, 'tel-local-suffix')], '')], ' ')], ' ');
    var a = { __proto__: null, name: name.slice(0, 256), company: first(t, 'organization'), street: street.slice(0, 512), city: first(t, 'address-level2'),
              region: first(t, 'address-level1'), postcode: first(t, 'postal-code'), country: first(t, 'country'),
              phone: phone.slice(0, 64), email: first(t, 'email') };
    return Object.keys(a).some(function (k) { return a[k]; }) ? a : null;
  }
  var MONTHS = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
  function monthOf(v) {
    var n = parseInt(String(v).replace(/\D/g, ''), 10);
    if (n >= 1 && n <= 12) return n;
    var i = MONTHS.indexOf(String(v).trim().toLowerCase().slice(0, 3));
    return i >= 0 ? i + 1 : 0;
  }
  function yearOf(v) {
    var d = String(v).replace(/\D/g, '');
    if (d.length === 2) return 2000 + parseInt(d, 10);
    return d.length === 4 ? parseInt(d, 10) : 0;
  }
  // The card typed in a form: number, name, expiry. Never the security code.
  var lastPostedCard = null;
  function captureCard(t) {
    var number = (t['cc-number'] || []).map(text).join('').replace(/[\s\-]/g, '');
    if (!/^\d{12,19}$/.test(number)) return;
    var name = first(t, 'cc-name') || join([first(t, 'cc-given-name'), first(t, 'cc-family-name')], ' ');
    var month = 0, year = 0, exp = first(t, 'cc-exp');
    var m0 = (t['cc-exp-month'] || [])[0], y0 = (t['cc-exp-year'] || [])[0];
    if (m0) month = monthOf(m0.tagName === 'SELECT' ? (m0.value || text(m0)) : text(m0));
    if (y0) year = yearOf(y0.tagName === 'SELECT' ? (y0.value || text(y0)) : text(y0));
    if (exp && (!month || !year)) {
      var e = exp.replace(/\s/g, ''), m = e.match(/^(\d{4})-(\d{1,2})$/);
      if (m) { year = yearOf(m[1]); month = monthOf(m[2]); }
      else if ((m = e.match(/^(\d{1,2})[\/\-.]?(\d{2}|\d{4})$/))) { month = monthOf(m[1]); year = yearOf(m[2]); }
    }
    var c = { __proto__: null, number: number, name: name.slice(0, 128), expMonth: month, expYear: year };
    var key = c.number + '\u0001' + c.name + '\u0001' + c.expMonth + '\u0001' + c.expYear;
    if (key === lastPostedCard) return;
    lastPostedCard = key;
    post({ __proto__: null, type: 'submit', token: token, kind: 'card', card: c });
  }
  function capture(el) {
    if (!el || !el.querySelectorAll && el.nodeType !== 1) return;
    // A field of the form: the detector groups by form.
    var probe = el.tagName === 'FORM' ? el.querySelector('input,select,textarea') : el;
    if (!probe) return;
    var info = analyze(probe);
    if (info.card) captureCard(info.sections.card || {});
    if (!info.address) return;
    // The focused (or most recently edited connected) field's section first, then the rest in order: the first with something in it.
    var anchorEl = (current && current.el && current.el.isConnected)
      ? current.el
      : (lastConnectedField && lastConnectedField.isConnected ? lastConnectedField : null);
    var names = Object.keys(info.sections).filter(function (n) { return n !== 'card'; }), mine = anchorEl && info.sectionOf(anchorEl);
    if (mine !== null && mine !== undefined && names.indexOf(mine) > 0) { names.splice(names.indexOf(mine), 1); names.unshift(mine); }
    for (var i = 0; i < names.length; i++) {
      var a = collectAddress(info.sections[names[i]]);
      if (!a) continue;
      var key = a.name + '\u0001' + a.company + '\u0001' + a.street + '\u0001' + a.city + '\u0001' +
        a.region + '\u0001' + a.postcode + '\u0001' + a.country + '\u0001' + a.phone + '\u0001' + a.email;
      if (key === lastPosted) return;
      lastPosted = key;
      post({ __proto__: null, type: 'submit', token: token, kind: 'address', address: a });
      return;
    }
  }

  // --- Fills ---------------------------------------------------------------------------------------------------------
  // Pure loop string/array operations using null-prototype containers (never triggering inherited Array.prototype
  // setters or invoking page-replaceable String.prototype / Array.prototype methods on secret values).
  function subStr(s, start, end) {
    var len = s.length;
    var a = start < 0 ? (len + start < 0 ? 0 : len + start) : (start > len ? len : start);
    var b = end === undefined ? len : (end < 0 ? (len + end < 0 ? 0 : len + end) : (end > len ? len : end));
    var out = '';
    for (var i = a; i < b; i++) out += s[i];
    return out;
  }
  function digitsOnly(s) {
    var out = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s[i];
      if (ch >= '0' && ch <= '9') out += ch;
    }
    return out;
  }
  function joinArr(arr, start, end, sep) {
    var out = '', isFirst = true;
    var lim = end === undefined ? arr.length : (end < 0 ? arr.length + end : end);
    if (lim > arr.length) lim = arr.length;
    for (var i = start < 0 ? 0 : start; i < lim; i++) {
      if (!arr[i]) continue;
      if (!isFirst) out += sep;
      out += arr[i];
      isFirst = false;
    }
    return out;
  }
  var WS_CHARS = {
    __proto__: null,
    ' ': 1, '\t': 1, '\r': 1, '\n': 1, '\f': 1, '\v': 1, '\u00a0': 1, '\u1680': 1,
    '\u2000': 1, '\u2001': 1, '\u2002': 1, '\u2003': 1, '\u2004': 1, '\u2005': 1,
    '\u2006': 1, '\u2007': 1, '\u2008': 1, '\u2009': 1, '\u200a': 1, '\u2028': 1,
    '\u2029': 1, '\u202f': 1, '\u205f': 1, '\u3000': 1, '\ufeff': 1
  };
  function splitSpaces(s) {
    var out = { __proto__: null, length: 0 }, cur = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s[i];
      if (WS_CHARS[ch] === 1) {
        if (cur) { out[out.length++] = cur; cur = ''; }
      } else cur += ch;
    }
    if (cur) out[out.length++] = cur;
    return out;
  }
  function splitLines(s) {
    var out = { __proto__: null, length: 0 }, cur = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s[i];
      if (ch === '\n') {
        if (cur) { out[out.length++] = cur; cur = ''; }
      } else cur += ch;
    }
    if (cur) out[out.length++] = cur;
    return out;
  }
  function flattenNewlines(s) {
    var out = '', i = 0, len = s.length;
    while (i < len) {
      var ch = s[i];
      if (WS_CHARS[ch] === 1) {
        var j = i, hasNL = false;
        while (j < len) {
          var c2 = s[j];
          if (c2 === '\n') { hasNL = true; j++; }
          else if (WS_CHARS[c2] === 1) j++;
          else break;
        }
        if (hasNL) out += ', ';
        else out += subStr(s, i, j);
        i = j;
      } else {
        out += ch; i++;
      }
    }
    return out;
  }
  function isHouseNumberToken(tok) {
    if (!tok || tok.length === 0) return false;
    var i = 0;
    while (i < tok.length && tok[i] >= '0' && tok[i] <= '9') i++;
    if (i === 0) return false;
    if (i === tok.length) return true;
    if (i === tok.length - 1) {
      var c = tok[i];
      return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    }
    return false;
  }
  var NORM_FOLD = {
    __proto__: null,
    A:'a', B:'b', C:'c', D:'d', E:'e', F:'f', G:'g', H:'h', I:'i', J:'j', K:'k', L:'l', M:'m',
    N:'n', O:'o', P:'p', Q:'q', R:'r', S:'s', T:'t', U:'u', V:'v', W:'w', X:'x', Y:'y', Z:'z',
    '\u00df':'ss', '\u1e9e':'ss', '\u00e6':'ae', '\u00c6':'ae', '\u0153':'oe', '\u0152':'oe',
    '\u0133':'ij', '\u0132':'ij', '\u00fe':'th', '\u00de':'th',
    '\u00f8':'o', '\u00d8':'o', '\u0142':'l', '\u0141':'l', '\u0111':'d', '\u0110':'d',
    '\u00f0':'d', '\u00d0':'d', '\u0131':'i', '\u0130':'i', '\u0127':'h', '\u0126':'h',
    '\u0167':'t', '\u0166':'t', '\u014b':'n', '\u014a':'n', '\u017f':'s'
  };
  function norm(s) {
    if (typeof s !== 'string') s = s ? String(s) : '';
    if (nativeNorm) {
      try { var r = nativeNorm(s); if (typeof r === 'string') return r; } catch (e) {}
    }
    if (strToLower) { try { s = strToLower(s); } catch (e) {} }
    if (strNormalize) { try { s = strNormalize(s, 'NFD'); } catch (e) {} }
    var out = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s[i];
      if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) out += ch;
      else if (NORM_FOLD[ch]) out += NORM_FOLD[ch];
    }
    return out;
  }
  function startsWithStr(hay, needle) {
    if (needle.length > hay.length) return false;
    for (var i = 0; i < needle.length; i++) if (hay[i] !== needle[i]) return false;
    return true;
  }
  function setSelect(el, candidates, okFill) {
    var wanted = { __proto__: null, length: 0 };
    for (var wi = 0; wi < candidates.length; wi++) {
      var w = norm(candidates[wi]);
      if (w) wanted[wanted.length++] = w;
    }
    var options = el.options, optLen = options ? options.length : 0, i, j;
    var pick = -1;
    for (j = 0; j < wanted.length && pick < 0; j++) {
      for (i = 0; i < optLen; i++) { if (norm(options[i].value) === wanted[j] || norm(options[i].text) === wanted[j]) { pick = i; break; } }
    }
    for (j = 0; j < wanted.length && pick < 0; j++) {
      if (wanted[j].length < 4) continue;
      for (i = 0; i < optLen; i++) { if (startsWithStr(norm(options[i].text), wanted[j])) { pick = i; break; } }
    }
    if (pick < 0) return 'nomatch';
    // Check native monotonic deadline and document stream LAST, immediately before mutating selectedIndex.
    if (okFill && !okFill()) return 'fail';
    if (pick === el.selectedIndex) return 'unchanged';
    if (nativeSet) { if (!nativeSet(el, 2, pick)) return 'fail'; }
    else if (setSelectIdx) { try { setSelectIdx(el, pick); } catch (e) { return 'fail'; } }
    else return 'fail';
    try {
      if (dispatchEv && NativeEvent) dispatchEv(el, new NativeEvent('input', { bubbles: true }));
      else el.dispatchEvent(new Event('input', { bubbles: true }));
    } catch (e) {}
    try {
      if (dispatchEv && NativeEvent) dispatchEv(el, new NativeEvent('change', { bubbles: true }));
      else el.dispatchEvent(new Event('change', { bubbles: true }));
    } catch (e) {}
    return 'ok';
  }
  // Which candidate a text field takes: a card expiry in the detector's format; a short field (≤ 3 characters) the short
  // one ("US", not "United States").
  function pickText(el, type, candidates, values, format) {
    var mm = ((values['cc-exp-month'] || { __proto__: null })[0] || '');
    var yyyy = ((values['cc-exp-year'] || { __proto__: null })[0] || '');
    var yy = subStr(yyyy, -2);
    if (type === 'cc-exp' && mm && yyyy) {
      if (format === 'MM/YYYY') return mm + '/' + yyyy;
      if (format === 'MMYY') return mm + yy;
      if (format === 'YYYY-MM') return yyyy + '-' + mm;
      return mm + '/' + yy;
    }
    if (type === 'cc-exp-year' && yyyy) return format === 'YY' ? yy : yyyy;
    if (type === 'cc-exp-month' && mm) return mm;
    var max = el.maxLength;
    if (max > 0 && max <= 3) { for (var i = 0; i < candidates.length; i++) if (candidates[i].length <= max) return candidates[i]; }
    return candidates[0];
  }
  function setText(el, value, okFill) {
    if (el.tagName === 'INPUT') value = flattenNewlines(value);
    var max = el.maxLength;
    if (max > 0 && value.length > max) value = subStr(value, 0, max);
    if (okFill && !okFill()) return false;
    if (nativeSet) { if (!nativeSet(el, el.tagName === 'TEXTAREA' ? 1 : 0, value)) return false; }
    else if (el.tagName === 'TEXTAREA') { if (setTextareaVal) { try { setTextareaVal(el, value); } catch (e) { return false; } } else return false; }
    else { if (setInputVal) { try { setInputVal(el, value); } catch (e) { return false; } } else return false; }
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
  function oneCand(v) { return { __proto__: null, length: 1, 0: v }; }
  // Candidates for a field: the ones sent, or derived from them (names, street lines, a house number, phone parts) for
  // the fields this form has.
  function candidatesFor(type, values, t) {
    if (values[type]) return values[type];
    var name = (values.name || { __proto__: null })[0];
    var street = (values['street-address'] || { __proto__: null })[0];
    var national = (values['tel-national'] || { __proto__: null })[0];
    if (type === 'cc-given-name' || type === 'cc-family-name') { name = (values['cc-name'] || { __proto__: null })[0]; type = subStr(type, 3); }
    if (name && (type === 'given-name' || type === 'additional-name' || type === 'family-name')) {
      var parts = splitSpaces(name);
      if (parts.length < 2) return type === 'given-name' ? oneCand(name) : null;
      var middle = !!t['additional-name'];
      if (type === 'family-name') return oneCand(parts[parts.length - 1]);
      if (type === 'given-name') return oneCand(middle ? parts[0] : joinArr(parts, 0, -1, ' '));
      return middle && parts.length > 2 ? oneCand(joinArr(parts, 1, -1, ' ')) : null;
    }
    if (street) {
      var lines = splitLines(street);
      if (type === 'address-line1' || type === 'address-line2' || type === 'address-line3') {
        var n = type === 'address-line1' ? 1 : (type === 'address-line2' ? 2 : 3);
        var last = !t['address-line' + (n + 1)] && !(n === 1 && t.apartment);
        var picked = last ? joinArr(lines, n - 1, undefined, ', ') : lines[n - 1];
        return picked ? oneCand(picked) : null;
      }
      if (type === 'apartment') return lines.length > 1 ? oneCand(joinArr(lines, 1, undefined, ', ')) : null;
      if (type === 'house-number' || type === 'street-name') {
        // "12 Main St" or "Hauptstraße 5".
        var line0 = lines[0] || '';
        var toks = splitSpaces(line0);
        if (toks.length >= 2 && isHouseNumberToken(toks[0])) {
          return oneCand(type === 'house-number' ? toks[0] : joinArr(toks, 1, undefined, ' '));
        }
        if (toks.length >= 2 && isHouseNumberToken(toks[toks.length - 1])) {
          return oneCand(type === 'house-number' ? toks[toks.length - 1] : joinArr(toks, 0, -1, ' '));
        }
        return type === 'street-name' && line0 ? oneCand(line0) : null;
      }
    }
    if (national && (type === 'tel-area-code' || type === 'tel-local' || type === 'tel-local-prefix' || type === 'tel-local-suffix')) {
      // A ten-digit (North American) number: 415 · 555 · 0100.
      var d = digitsOnly(national);
      if (d.length !== 10) return null;
      if (type === 'tel-area-code') return oneCand(subStr(d, 0, 3));
      if (type === 'tel-local') return oneCand(subStr(d, 3));
      if (type === 'tel-local-prefix') return oneCand(subStr(d, 3, 6));
      return oneCand(subStr(d, 6));
    }
    return null;
  }
  // A fill goes to the focused field's form; an explicit companion card fill reaches non-focused companion frames
  // (sent only non-sensitive card types by the app), which keep what is already typed. Returns true iff the target
  // validated and accepted the fill AFTER the last synchronous page callback (gating companion card-frame dispatch).
  function parseAllowedTypes(raw) {
    if (raw === null || raw === undefined) return null;
    var out = { __proto__: null };
    if (typeof raw === 'string') {
      var cur = '';
      for (var i = 0; i < raw.length; i++) {
        var ch = raw[i];
        if (ch === ',') { if (cur) { out[cur] = 1; cur = ''; } }
        else cur += ch;
      }
      if (cur) out[cur] = 1;
      return out;
    }
    if (typeof raw === 'object' && typeof raw.length === 'number') {
      for (var j = 0; j < raw.length; j++) {
        if (typeof raw[j] === 'string' && raw[j]) out[raw[j]] = 1;
      }
      return out;
    }
    return null;
  }
  function fill(kind, values, expectedFieldId, companion, notExpired, trustedVals, allowedTypes) {
    var rejected = function () { return { __proto__: null, accepted: false, wrote: false }; };
    if (!values || typeof values !== 'object') return rejected();
    drainMutations();
    var startGen = streamGen;
    var startSelGen = selectionGen;
    var aborted = false;
    var okFill = function () {
      return !aborted && streamGen === startGen && canaryIntact() && !!document.documentElement &&
        (!streamDocEl || document.documentElement === streamDocEl) &&
        (typeof notExpired !== 'function' || !!notExpired());
    };
    if (!okFill()) return rejected();
    var isCompanion = companion === true;
    var focusedHere = false;
    if (isCompanion) {
      if (kind !== 'card') return rejected();
    } else {
      if (!current || !current.el || !current.el.isConnected || current.el.ownerDocument !== document ||
          current.kind !== kind || !usable(current.el)) return rejected();
      if (typeof expectedFieldId === 'number' && expectedFieldId > 0 &&
          (fieldIdOf(current.el) !== expectedFieldId || current.fieldId !== expectedFieldId)) return rejected();
      if ((current.el.form || null) !== current.form) return rejected();
      // Chromium can change document.activeElement while the WebView is unfocused (during Touch ID) without firing
      // focusout/focusin: verify the live focused element directly before writing.
      if (deepActiveElement() !== current.el) return rejected();
      focusedHere = true;
    }
    var allowedSet = parseAllowedTypes(allowedTypes);
    // Snapshot the focused target's immutable binding and validate the destination form, section, and role BEFORE
    // inspecting any secret values (so refocusing a reclassified field cannot rewrite `current` out from under us).
    var focused = focusedHere ? current.el : null;
    var origFocusedForm = focusedHere ? current.form : null;
    var origFocusedType = focusedHere ? current.type : null;
    var origSection = focusedHere ? current.section : 'card';
    var origFieldId = focusedHere ? current.fieldId : 0;
    if (focusedHere && (!(origFieldId > 0) || fieldIdOf(focused) !== origFieldId)) return rejected();
    var info = focusedHere ? analyze(focused) : analyzeDocument();
    if (focusedHere) {
      if (!info || !info[kind]) return rejected();
      if (info.typeOf(focused) !== origFocusedType || info.sectionOf(focused) !== origSection) return rejected();
    }
    var t = (focusedHere ? info.sections[origSection] : info.sections.card) || null;
    if (!t) return rejected();
    // Capture every destination element, owner form, maxLength, and format BEFORE the first write so an earlier
    // field's input/change callback cannot reparent another field into a different form before its owner is recorded.
    var plan = { __proto__: null, length: 0 };
    for (var pType in t) {
      if (pType === 'cc-csc') continue; // never: the person types it
      if (allowedSet && allowedSet[pType] !== 1) continue;
      var pList = t[pType];
      if (!pList || !pList.length) continue;
      var pItems = { __proto__: null, length: 0 };
      for (var ri = 0; ri < pList.length; ri++) {
        var rEl = pList[ri];
        pItems[pItems.length++] = {
          __proto__: null,
          el: rEl,
          max: rEl.maxLength,
          form: rEl.form || null,
          format: info.formatOf(rEl)
        };
      }
      plan[plan.length++] = { __proto__: null, type: pType, items: pItems };
    }
    if (!trustedVals) {
      var safeValues = { __proto__: null };
      for (var vk in values) {
        if (hasOwn(values, vk)) safeValues[vk] = values[vk];
      }
      values = safeValues;
    }
    // Always re-analyze after every synchronous page callback (a CSS stylesheet toggle can reveal a password field
    // without emitting a DOM mutation record), and on every check for cards.
    var cachedInfo = info, infoDirty = false;
    var getLiveInfo = function (force) {
      if (force || infoDirty) { cachedInfo = analyze(focused); infoDirty = false; }
      return cachedInfo;
    };
    var markAfterCallback = function () { infoDirty = true; };
    var focusedStillValid = function (forceRefresh) {
      if (!focusedHere) return true;
      drainMutations();
      if (selectionGen !== startSelGen) return false;
      var liveActive = deepActiveElement();
      if (liveActive !== focused && (!activeFillPlan || !isApprovedFillFocusTarget(liveActive))) return false;
      if (!focused || !focused.isConnected || focused.ownerDocument !== document ||
          (focused.form || null) !== origFocusedForm || !usable(focused) ||
          fieldIdOf(focused) !== origFieldId) return false;
      var liveInfo = getLiveInfo(forceRefresh || kind === 'card');
      if (!liveInfo || !liveInfo[kind]) return false;
      return liveInfo.typeOf(focused) === origFocusedType && liveInfo.sectionOf(focused) === origSection;
    };
    var stillMatches = function (el, expectedType, origElForm, forceRefresh) {
      if (!el || !el.isConnected || el.ownerDocument !== document || !usable(el)) return false;
      if (allowedSet && allowedSet[expectedType] !== 1) return false;
      if ((el.form || null) !== origElForm) return false;
      if (focusedHere) {
        if ((el.form || null) !== origFocusedForm) return false;
        if (!focusedStillValid(forceRefresh)) return false;
        var liveInfo = getLiveInfo(false);
        return !!liveInfo && liveInfo.typeOf(el) === expectedType && expectedType !== 'cc-csc' && liveInfo.sectionOf(el) === origSection;
      }
      var live = D.field(el);
      return !!live && live.type === expectedType && live.type !== 'cc-csc';
    };
    var accepted = false;
    var wroteAny = false;
    var prevFillPlan = activeFillPlan, prevFillCsc = activeFillCsc, prevFillFocused = activeFillFocused, prevFillForm = activeFillForm;
    var prevFillKind = activeFillKind, prevFillSection = activeFillSection, prevFillAllowed = activeFillAllowed;
    var plannedCsc = null;
    var fillFocusRoot = null;
    var onFillFocusOut = null;
    if (focusedHere) {
      var planned = { __proto__: null, length: 1, 0: { __proto__: null, el: focused, type: origFocusedType, form: origFocusedForm } };
      for (var fi = 0; fi < plan.length; fi++) {
        var fType = plan[fi].type;
        var fItems = plan[fi].items;
        for (var fj = 0; fj < fItems.length; fj++) {
          var fEl = fItems[fj].el;
          var seenPlan = false;
          for (var pk = 0; pk < planned.length; pk++) {
            if (planned[pk].el === fEl) { seenPlan = true; break; }
          }
          if (!seenPlan) planned[planned.length++] = { __proto__: null, el: fEl, type: fType, form: fItems[fj].form };
        }
      }
      // Snapshot pre-existing security code boxes as focus-only destinations so a newly inserted or repurposed
      // cc-csc field cannot bypass the focus guard or receive final focus.
      plannedCsc = { __proto__: null, length: 0 };
      if (kind === 'card' && t['cc-csc'] && t['cc-csc'].length) {
        for (var csci = 0; csci < t['cc-csc'].length; csci++) {
          var cscEl = t['cc-csc'][csci];
          if (cscEl && (cscEl.form || null) === origFocusedForm && !hasItem(plannedCsc, cscEl)) {
            plannedCsc[plannedCsc.length++] = cscEl;
          }
        }
      }
      activeFillPlan = planned;
      activeFillCsc = plannedCsc;
      activeFillFocused = focused;
      activeFillForm = origFocusedForm;
      activeFillKind = kind;
      activeFillSection = origSection;
      activeFillAllowed = allowedSet;
      fillFocusRoot = (focused && focused.getRootNode) ? focused.getRootNode() : document;
      onFillFocusOut = function (e) {
        var dest = e && e.relatedTarget;
        var deepDest = deepFocusFrom(dest);
        if (!deepDest || !isApprovedFillFocusTarget(deepDest)) selectionGen++;
      };
      if (fillFocusRoot) addEvent(fillFocusRoot, 'focusout', onFillFocusOut, true);
    }
    try {
      for (var pIdx = 0; pIdx < plan.length; pIdx++) {
        if (!okFill() || !focusedStillValid(false)) { aborted = true; break; }
        var entry = plan[pIdx], type = entry.type, rawSnap = entry.items;
        // Skip populated non-targets first and validate at least one destination element BEFORE touching secret values.
        var hasEligible = false;
        for (var pi = 0; pi < rawSnap.length; pi++) {
          var pel = rawSnap[pi].el;
          if (pel !== focused && !isEmpty(pel)) continue;
          if (stillMatches(pel, type, rawSnap[pi].form, false)) { hasEligible = true; break; }
        }
        if (!hasEligible) continue;
        var rawCand = candidatesFor(type, values, t);
        if (!rawCand || !rawCand.length) continue;
        var candidates = { __proto__: null, length: 0 };
        for (var ci = 0; ci < rawCand.length && candidates.length < 4; ci++) {
          if (typeof rawCand[ci] === 'string' && rawCand[ci]) candidates[candidates.length++] = rawCand[ci];
        }
        if (!candidates.length) continue;
        // A number split across boxes: each takes the next digits, as many as it holds (Chromium's split fill). Only
        // boxes too short for the whole number are parts: two full-length boxes (a "confirm card number") each get it.
        var digits = digitsOnly(candidates[0]), at = 0;
        var isSplit = false;
        if (type === 'cc-number' && rawSnap.length > 1 && digits.length > 0) {
          isSplit = true;
          for (var sj = 0; sj < rawSnap.length; sj++) {
            if (!(rawSnap[sj].max > 0 && rawSnap[sj].max < digits.length)) { isSplit = false; break; }
          }
        }
        if (isSplit) {
          for (var si = 0; si < rawSnap.length; si++) {
            if (!okFill()) { aborted = true; break; }
            var item = rawSnap[si], sel = item.el;
            if (!stillMatches(sel, type, item.form, false) || sel.maxLength !== item.max ||
                sel.maxLength <= 0 || sel.maxLength >= digits.length) {
              aborted = true;
              break;
            }
            var part = subStr(digits, at, at + item.max);
            at += part.length;
            if (part && (sel === focused || isEmpty(sel))) {
              var okPart = setText(sel, part, function () {
                return okFill() && stillMatches(sel, type, item.form, false) && sel.maxLength === item.max && okFill();
              });
              markAfterCallback();
              if (!okPart) { aborted = true; break; }
              wroteAny = true;
            }
          }
          continue;
        }
        for (var ei = 0; ei < rawSnap.length; ei++) {
          if (!okFill() || !focusedStillValid(false)) { aborted = true; break; }
          var eItem = rawSnap[ei], el = eItem.el;
          if (el !== focused && !isEmpty(el)) continue;
          if (!stillMatches(el, type, eItem.form, false)) continue;
          var okWrite = function () { return okFill() && stillMatches(el, type, eItem.form, false) && okFill(); };
          if (el.tagName === 'SELECT') {
            var selRes = setSelect(el, candidates, okWrite);
            markAfterCallback();
            if (selRes === 'ok') wroteAny = true;
            if (selRes === 'fail' || !okFill() || !focusedStillValid(false)) { aborted = true; break; }
          } else {
            var wroteOk = setText(el, pickText(el, type, candidates, values, eItem.format), okWrite);
            markAfterCallback();
            if (!wroteOk) { aborted = true; break; }
            wroteAny = true;
          }
        }
      }
      listShowing = false; unfollow();
      // Revalidate the original primary target AFTER the last synchronous page callback before acknowledging.
      accepted = !aborted && okFill() && focusedStillValid(true);
      // The security code is the person's to type: it gets the focus (in the frame they were typing in), strictly
      // limited to a pre-existing security code element snapshotted before the fill began.
      if (accepted && wroteAny && focusedHere && kind === 'card' && focused && focused.isConnected && okFill() &&
          plannedCsc && plannedCsc.length) {
        var cscLiveInfo = getLiveInfo(true);
        var cscTarget = null;
        for (var ci2 = 0; ci2 < plannedCsc.length; ci2++) {
          var ce = plannedCsc[ci2];
          if (ce && ce.isConnected && ce.ownerDocument === document && (ce.form || null) === origFocusedForm &&
              usable(ce) && ce.value === '' && cscLiveInfo && cscLiveInfo.card &&
              cscLiveInfo.typeOf(ce) === 'cc-csc' && cscLiveInfo.sectionOf(ce) === 'card') {
            cscTarget = ce;
            break;
          }
        }
        if (cscTarget) {
          try { internalFocusEl = cscTarget; cscTarget.focus(); } catch (e) {} finally { internalFocusEl = null; }
          accepted = okFill() && focusedStillValid(true);
        }
      }
    } catch (e) {
      accepted = false;
    } finally {
      if (fillFocusRoot && onFillFocusOut) removeEvent(fillFocusRoot, 'focusout', onFillFocusOut, true);
      activeFillPlan = prevFillPlan;
      activeFillCsc = prevFillCsc;
      activeFillFocused = prevFillFocused;
      activeFillForm = prevFillForm;
      activeFillKind = prevFillKind;
      activeFillSection = prevFillSection;
      activeFillAllowed = prevFillAllowed;
    }
    return { __proto__: null, accepted: accepted, wrote: wroteAny };
  }
  function handle(p) {
    if (p.action === 'fill') fill(p.kind, p.values, p.expectedFieldId, p.companion, null, false, p.allowedTypes);
    else if (p.action === 'list') {
      if (typeof p.seq === 'number' && p.seq !== listSeq) return;
      if (p.showing && (lastFocusGen !== streamGen || !current || !current.el || !current.el.isConnected ||
          !isEmpty(current.el) || (!listShowing && !focusSent && deepActiveElement() !== current.el))) {
        listShowing = false;
        focusSent = false;
        unfollow();
        postHide();
        return;
      }
      listShowing = !!p.showing;
      if (!listShowing) focusSent = false;
      follow();
    }
  }
  // As the login script's: while the list shows, the field's place is looked at again at once and then whenever it moves
  // or changes size (the detector's `follow`), and posted when the page moved it; a field no longer drawn hides the list.
  function follow() {
    unfollow();
    if (!listShowing || !current || !posted || posted.el !== current.el || !followField() || typeof D.follow !== 'function') return;
    placeWatch = D.follow(current.el, followField);
  }
  function unfollow() {
    if (placeWatch) placeWatch.stop();
    placeWatch = null;
  }
  function followField() {
    var c = current;
    if (!listShowing || !c || !posted || posted.el !== c.el || deepActiveElement() !== c.el) return false;
    var r = rectOf(c.el), was = posted.rect;
    if (!c.el.isConnected || (r.width === 0 && r.height === 0)) {
      listShowing = false; unfollow();
      postHide();
      return false;
    }
    if ((Math.abs(r.x - was.x) >= 1 || Math.abs(r.y - was.y) >= 1 || Math.abs(r.width - was.width) >= 1 || Math.abs(r.height - was.height) >= 1) &&
        isEmpty(c.el)) postFocus(c);
    return true;
  }

  // Which card fields this frame has, when that changes (after load, and as the page adds fields).
  var announcedCard = '', scanTimer = null;
  function announceCardFields() {
    if (!token) return;
    if (!streamDocEl && document.documentElement) streamDocEl = document.documentElement;
    var types = analyzeDocument().cardTypes.sort(), key = types.join(',');
    if (key === announcedCard) return;
    announcedCard = key;
    if (key !== '') streamPosted = true;
    post({ __proto__: null, type: 'cardFrame', token: token, types: types });
  }
  var scanAgainAt = 0;
  function scheduleScan(wait) {
    if (scanTimer !== null) clearTimer(window, scanTimer);
    var gen = streamGen;
    scanTimer = setTimer(window, function () {
      scanTimer = null;
      if (gen !== streamGen) return;
      announceCardFields();
      if (scanAgainAt) { var later = Math.max(0, scanAgainAt - Date.now()); scanAgainAt = 0; scheduleScan(later); }
    }, wait === undefined ? 400 : wait);
  }
  // The page's changes come from the detector's shared watch (one for this script and the login one). With the
  // changes' records: an added input or select, or an added element holding one (moved ones too), as before. Without
  // (the watch looking again after letting go of the page for a moment): it can't tell what was added or moved, so any
  // input or select on the page asks for a scan 400 ms on. It never puts off a scan already due: it asks for one more,
  // 400 ms after itself, once that one has run.
  function changed(mutations) {
    if (lastConnectedField && (!lastConnectedField.isConnected || wasRemovedInRecords(mutations, lastConnectedField))) {
      lastConnectedField = null;
    }
    if (current && current.el && (!current.el.isConnected || wasRemovedInRecords(mutations, current.el))) {
      retireBinding(current.el);
      current = null;
      posted = null;
      focusedOffset = false;
      focusSent = false;
      listShowing = false;
      unfollow();
      lastSelectedEl = null;
      lastSelectedForm = null;
      lastSelectedSection = null;
      lastSelectedType = null;
      selectionGen++;
      syncCurrentShadowObservers(null);
      listSeq++;
      post({ __proto__: null, type: 'blur', token: token, seq: listSeq, detached: true });
      if (watchHandle && watchHandle.wake) watchHandle.wake();
    }
    // Patch 0026's native path: the engine's wake means a form, input or select was added, moved or taken away. Like
    // the look again, it can't tell which, so it never puts off a scan already due (fields taken away every few hundred
    // ms would otherwise keep putting off the announcement of card fields added once).
    if (!mutations || mutations === D.ENGINE) {
      if (!document.querySelector('input,select')) return;
      if (scanTimer === null) scheduleScan(); else scanAgainAt = Date.now() + 400;
      return;
    }
    for (var i = 0; i < mutations.length; i++) {
      var added = mutations[i].addedNodes;
      for (var j = 0; j < added.length; j++) {
        var n = added[j];
        if (n.nodeType === 1 && (/^(INPUT|SELECT)$/.test(n.tagName) || (n.querySelector && n.querySelector('input,select')))) { scanAgainAt = 0; scheduleScan(); return; }
      }
    }
  }
  function onDocFocusIn(e) { onFocus(eventTarget(e), false); }
  // A click on a field shows the list too: it may already be focused (list dismissed with ⎋).
  function onDocPointerDown(e) { onFocus(eventTarget(e), true); }
  function onDocSubmit(e) { capture(e.target); }
  function onDocClick(e) {
    var t = eventTarget(e);
    var b = t && t.closest ? t.closest('button,input[type=submit],input[type=image],[role=button]') : null;
    if (!b) return;
    if (lastConnectedField && !lastConnectedField.isConnected) lastConnectedField = null;
    var savedRoot = (current && current.el && current.el.isConnected) ? current.el : lastConnectedField;
    var root = b.form || b.closest('form') || savedRoot;
    if (root) {
      var clickGen = streamGen;
      setTimer(window, function () { if (clickGen === streamGen) capture(root); }, 0);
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
      if (current && deepActiveElement() === current.el && isEmpty(current.el)) postFocus(current);
    }, 300);
  }
  function onWinMessage(e) {
    var d = e.data;
    if (!d || typeof d !== 'object') return;
    var o = d.__dewAfOffset;
    if (!o || typeof o.token !== 'string' || !/^[a-z0-9]{8,32}$/.test(o.token) || !isFinite(o.x) || !isFinite(o.y)) return;
    var frames = document.querySelectorAll('iframe,frame');
    for (var i = 0; i < frames.length; i++) {
      if (frames[i].contentWindow !== e.source) continue;
      var r = frames[i].getBoundingClientRect();
      var next = { token: o.token, x: o.x + r.left + frames[i].clientLeft, y: o.y + r.top + frames[i].clientTop };
      if (isTop) post({ __proto__: null, type: 'offset', token: o.token, x: next.x, y: next.y });
      else { try { window.parent.postMessage({ __dewAfOffset: next }, '*'); } catch (err) {} }
      break;
    }
  }
  function onWinPageHide() {
    streamGen++;
    focusSeq++;
    listSeq++;
    selectionGen++;
    lastSelectedEl = null;
    lastSelectedForm = null;
    lastSelectedSection = null;
    lastSelectedType = null;
    syncCurrentShadowObservers(null);
    if (scrollTimer !== null) { clearTimer(window, scrollTimer); scrollTimer = null; }
    if (scanTimer !== null) { clearTimer(window, scanTimer); scanTimer = null; }
    scanAgainAt = 0;
    var oldToken = token;
    var hadState = !!oldToken && (streamPosted || listShowing || focusSent || announcedCard !== '');
    listShowing = false;
    unfollow();
    posted = null;
    focusSent = false;
    focusedOffset = false;
    lastFocusGen = -1;
    current = null;
    lastConnectedField = null;
    announcedCard = '';
    streamPosted = false;
    streamDocEl = null;
    clearWatchedRoots();
    token = safeToken();
    armCanary();
    if (watchHandle && watchHandle.wake) watchHandle.wake();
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
    lastSelectedSection = null;
    lastSelectedType = null;
    syncCurrentShadowObservers(null);
    listShowing = false;
    unfollow();
    posted = null;
    focusSent = false;
    focusedOffset = false;
    lastFocusGen = -1;
    current = null;
    lastConnectedField = null;
    announcedCard = '';
    streamPosted = false;
    streamDocEl = null;
    clearWatchedRoots();
    token = safeToken();
    armCanary();
    if (watchHandle && watchHandle.wake) watchHandle.wake();
    announceCardFields();
  }
  function bindListeners() {
    addEvent(document, 'focusin', onDocFocusIn, true);
    addEvent(document, 'pointerdown', onDocPointerDown, true);
    addEvent(document, 'submit', onDocSubmit, true);
    addEvent(document, 'click', onDocClick, true);
    addEvent(window, 'pagehide', onWinPageHide);
    addEvent(window, 'pageshow', onWinPageShow);
    addEvent(window, 'scroll', reposition, true);
    addEvent(window, 'resize', reposition);
    addEvent(window, 'message', onWinMessage);
    armCanary();
  }
  if (typeof D.watch === 'function') watchHandle = D.watch({ tick: changed, eager: function () { return !!(current && current.el); } });
  if (document.readyState === 'loading') addEvent(document, 'DOMContentLoaded', announceCardFields, { once: true });
  else if (window.__dewFieldsLateReason !== 'focusin' && window.__dewFieldsLateReason !== 'pointerdown' && window.__dewFieldsLateReason !== 'keydown') announceCardFields();

  bindListeners();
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
    lastSelectedSection = null;
    lastSelectedType = null;
    syncCurrentShadowObservers(null);
    var oldToken = token;
    var hadState = !!oldToken && (streamPosted || listShowing || focusSent || announcedCard !== '');
    token = safeToken();
    if (scrollTimer !== null) { clearTimer(window, scrollTimer); scrollTimer = null; }
    listShowing = false;
    unfollow();
    posted = null;
    focusSent = false;
    streamPosted = false;
    streamDocEl = null;
    lastFocusGen = -1;
    current = null;
    lastConnectedField = null;
    focusedOffset = false;
    lastPosted = null;
    lastPostedCard = null;
    if (NativeWeakSet) watchedInputs = new NativeWeakSet();
    if (NativeWeakMap) { fieldBindings = new NativeWeakMap(); }
    fbEls = []; fbMeta = [];
    clearWatchedRoots();
    if (scanTimer !== null) { clearTimer(window, scanTimer); scanTimer = null; }
    scanAgainAt = 0;
    announcedCard = '';
    bindListeners();
    if (hadState) post({ __proto__: null, type: 'reset', token: oldToken }, true);
    if (document.readyState === 'loading') whenDocumentReady(announceCardFields);
    else announceCardFields();
    if (watchHandle && watchHandle.wake) watchHandle.wake();
  }
  function repostOffset() {
    if (isTop || !focusedOffset || !current || deepActiveElement() !== current.el || !token) return;
    try { window.parent.postMessage({ __dewAfOffset: { token: token, x: 0, y: 0 } }, '*'); } catch (e) {}
  }
  function setRand(fn) {
    if (typeof fn === 'function') nativeRand = fn;
    var hadToken = !!token;
    if (!token || (!streamPosted && !listShowing && !focusSent && announcedCard === '')) token = safeToken();
    if (!canaryName) armCanary();
    if (!hadToken && token && document.readyState !== 'loading') announceCardFields();
  }

  function dispatchValues(action, targetOrigin, pageOrigin, reqToken, kind, values, showing, seq, expectedFieldId, companion, notExpired, trustedVals, allowedTypes) {
    var fail = function () { return { __proto__: null, accepted: false, wrote: false }; };
    if (!token || reqToken !== token || targetOrigin !== ORIGIN) return fail();
    if (action === 'fill') {
      if (typeof pageOrigin !== 'string' || pageOrigin !== topOrigin()) return fail();
      if (!canaryIntact() || !document.documentElement || (streamDocEl && document.documentElement !== streamDocEl)) {
        rebind();
        return fail();
      }
      if (typeof notExpired === 'function' && !notExpired()) return fail();
      return fill(kind, values, expectedFieldId, companion, notExpired, trustedVals, allowedTypes);
    }
    if (action === 'list') {
      var q = { __proto__: null };
      q.action = 'list'; q.showing = showing; q.seq = seq;
      handle(q);
      return { __proto__: null, accepted: true, wrote: false };
    }
    return fail();
  }
  function dispatchPrimitive(action, targetOrigin, pageOrigin, reqToken, kind, showing, seq, expectedFieldId, companion, notExpired, allowedTypesStr) {
    var vals = null;
    if (action === 'fill') {
      vals = { __proto__: null };
      for (var i = 11; i + 1 < arguments.length; i += 2) {
        var k = arguments[i], v = arguments[i + 1];
        if (typeof k !== 'string' || typeof v !== 'string') continue;
        var a = vals[k];
        if (!a) vals[k] = { __proto__: null, length: 1, 0: v };
        else if (a.length < 4) a[a.length++] = v;
      }
    }
    return dispatchValues(action, targetOrigin, pageOrigin, reqToken, kind, vals, showing, seq, expectedFieldId, companion, notExpired, true, allowedTypesStr);
  }
  var api = {
    // Run by the engine in this frame alone; this frame's own origin and token only, never passed on.
    dispatch: function (p) {
      if (!p) return { __proto__: null, accepted: false, wrote: false };
      return dispatchValues(own(p, 'action'), own(p, 'targetOrigin'), own(p, 'pageOrigin'), own(p, 'token'),
                            own(p, 'kind'), own(p, 'values'), own(p, 'showing'), own(p, 'seq'),
                            own(p, 'expectedFieldId'), own(p, 'companion'), null, false, own(p, 'allowedTypes'));
    },
    repostOffset: repostOffset
  };
  try {
    Object.freeze(api);
    Object.defineProperty(window, '__dewAutofill', {
      value: api,
      writable: false, enumerable: false, configurable: false
    });
  } catch (e) {}
  if (window.__dewAutofill !== api) return;
  return [
    api,
    rebind,
    focusActive,
    dispatchPrimitive,
    function () { return canaryIntact() && !!document.documentElement; },
    setRand,
    repostOffset
  ];
})();
"""#
  // swiftlint:enable line_length
}

/// What an entry is.
public enum AutofillKind: String, Codable, Sendable {
  case address, card
}

/// A validated message from the address script. Bodies come from page main worlds and are untrusted: unknown types,
/// malformed tokens, oversized strings and non-finite numbers are rejected.
public enum AutofillPageMessage: Equatable, Sendable {
  /// `types`: the field types of the focused field's form section (what a fill there is sent values for).
  case focus(token: String, kind: AutofillKind, field: String, types: [String], rect: CGRect, devicePixelRatio: Double, empty: Bool, seq: Int?, fieldId: Int? = nil)
  case hide(token: String, seq: Int?)
  case blur(token: String, seq: Int?, detached: Bool = false)
  case reset(token: String)
  case submitAddress(token: String, address: SavedAddress)
  /// A card the page submitted: its number and name, and the card as lists show it (no security code, ever).
  case submitCard(token: String, card: SavedCard, secret: CardSecret)
  /// The frame's card fields (types, no values); empty: none any more.
  case cardFrame(token: String, types: [String])
  case offset(token: String, x: Double, y: Double)

  public var token: String {
    switch self {
    case .focus(let t, _, _, _, _, _, _, _, _), .hide(let t, _), .blur(let t, _, _), .reset(let t), .submitAddress(let t, _), .submitCard(let t, _, _),
         .cardFrame(let t, _), .offset(let t, _, _):
      return t
    }
  }

  static let maxBodyLength = 8192

  public static func decode(_ body: String) -> AutofillPageMessage? {
    guard body.utf8.count <= maxBodyLength, let data = body.data(using: .utf8),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let type = object["type"] as? String, let token = object["token"] as? String, PasswordsPageMessage.isToken(token) else { return nil }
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
    case "focus":
      guard let kind = (object["kind"] as? String).flatMap(AutofillKind.init(rawValue:)),
            let field = object["field"] as? String, let type = FieldType(rawValue: field), AutofillPageScript.kind(of: type) == kind,
            let rect = object["rect"] as? [String: Any],
            let x = (rect["x"] as? NSNumber)?.doubleValue, let y = (rect["y"] as? NSNumber)?.doubleValue,
            let width = (rect["width"] as? NSNumber)?.doubleValue, let height = (rect["height"] as? NSNumber)?.doubleValue,
            [x, y, width, height].allSatisfy({ $0.isFinite && abs($0) <= 100_000 }), width >= 0, height >= 0,
            let dpr = number("dpr", in: 0.25...16) else { return nil }
      // The section's field types, of the focused field's kind; the focused field's own type at least.
      let listed = (object["types"] as? [String] ?? []).prefix(40).filter { FieldType(rawValue: $0).flatMap(AutofillPageScript.kind(of:)) == kind }
      var types: [String] = []
      for t in [field] + listed where !types.contains(t) { types.append(t) }
      return .focus(token: token, kind: kind, field: field, types: types, rect: CGRect(x: x, y: y, width: width, height: height),
                    devicePixelRatio: dpr, empty: object["empty"] as? Bool ?? true, seq: seq, fieldId: fieldId)
    case "cardFrame":
      // Card field types (the detector's), the security code aside.
      guard let types = object["types"] as? [String], types.count <= 16,
            types.allSatisfy({ FieldType(rawValue: $0).map { AutofillPageScript.kind(of: $0) == .card } ?? false }) else { return nil }
      return .cardFrame(token: token, types: types)
    case "hide":
      return .hide(token: token, seq: seq)
    case "blur":
      return .blur(token: token, seq: seq, detached: object["detached"] as? Bool ?? false)
    case "reset":
      return .reset(token: token)
    case "submit" where object["kind"] as? String == AutofillKind.card.rawValue:
      guard let fields = object["card"] as? [String: Any], let number = fields["number"] as? String, number.count <= 19,
            CardNumber.isValid(number) else { return nil }
      let name = fields["name"] as? String ?? ""
      let month = (fields["expMonth"] as? NSNumber)?.intValue ?? 0, year = (fields["expYear"] as? NSNumber)?.intValue ?? 0
      guard name.count <= 128 else { return nil }
      let secret = CardSecret(number: number, nameOnCard: name)
      let card = SavedCard(number: secret.number, expMonth: (1...12).contains(month) ? month : 0,
                           expYear: (2000...2100).contains(year) ? year : 0)
      return .submitCard(token: token, card: card, secret: secret)
    case "submit":
      guard object["kind"] as? String == AutofillKind.address.rawValue, let fields = object["address"] as? [String: Any] else { return nil }
      func field(_ key: String, max: Int = 256) -> String? {
        guard let value = fields[key] else { return "" }
        guard let string = value as? String, string.count <= max else { return nil }
        return string
      }
      guard let name = field("name"), let company = field("company"), let street = field("street", max: 512), let city = field("city"),
            let region = field("region"), let postcode = field("postcode"), let country = field("country"), let phone = field("phone", max: 64),
            let email = field("email") else { return nil }
      let address = SavedAddress(fullName: name, company: company, street: street, city: city, region: region, postcode: postcode,
                                 country: country, phone: phone, email: email).trimmed
      guard !address.isEmpty else { return nil }
      return .submitAddress(token: token, address: address)
    case "offset":
      guard let x = number("x"), let y = number("y") else { return nil }
      return .offset(token: token, x: x, y: y)
    default:
      return nil
    }
  }
}
