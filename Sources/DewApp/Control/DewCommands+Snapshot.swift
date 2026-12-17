import AppKit
import DewCore

/// `dew snapshot`, the refs it shares with `dew elements`, `click` and `type --into`, and `--settled`.
/// The page scripts run in Dew's own isolated world: they see the page's DOM, the page can't see them or what they keep
/// (the refs), and what they keep lasts exactly as long as the document. Nothing here asks for the accessibility tree:
/// building it froze a 55k-node page for about a second.
extension DewCommands {
  // MARK: Dew's world

  /// Runs `script` in Dew's isolated world in the page's main frame; the result, decoded from JSON (nil for undefined).
  func evaluateInDewWorld(_ browser: any BrowserHandle, _ script: String) async throws -> Any? {
    try await evaluate(browser, script, inContext: try await dewWorld(browser))
  }

  /// The execution context of Dew's world in the page's top document, noted as Dew's (`DewWorldContexts`): a `dew cdp`
  /// client can't run anything in it.
  func dewWorld(_ browser: any BrowserHandle) async throws -> Int {
    try refuseUnderErrorCard(browser)
    let tree = Self.object(try await browser.devToolsMethod("Page.getFrameTree", params: [:]))
    guard let frame = ((tree["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String else {
      throw Failure("the page has no document yet")
    }
    // The same world each time (DevTools keeps one per name and frame); a new document gets a fresh context in it.
    let world = Self.object(try await browser.devToolsMethod("Page.createIsolatedWorld", params: ["frameId": frame, "worldName": ScopedCDPPolicy.dewWorld]))
    guard let context = (world["executionContextId"] as? NSNumber)?.intValue else { throw Failure("the page has no document yet") }
    DewWorldContexts.shared.note(context, in: browser)
    return context
  }

  func evaluate(_ browser: any BrowserHandle, _ script: String, inContext context: Int) async throws -> Any? {
    try refuseUnderErrorCard(browser)
    // The page still the one allowed (no await between this and the call).
    try refuseMovedPage(browser)
    let answer = Self.object(try await browser.devToolsMethod("Runtime.evaluate", params: [
      "expression": script, "contextId": context, "returnByValue": true, "awaitPromise": true,
    ]))
    if let exception = answer["exceptionDetails"] as? [String: Any] {
      let message = (exception["exception"] as? [String: Any])?["description"] as? String ?? exception["text"] as? String ?? "an exception"
      throw Failure("the page script failed: \(Self.clip(message, 200))")
    }
    return (answer["result"] as? [String: Any])?["value"]
  }

  static func object(_ json: String) -> [String: Any] {
    DewPageJSON.parse(json) as? [String: Any] ?? [:]
  }

  // MARK: Refs

  /// The document's refs, made on first use. Numbers go on from `start`, the highest the page has given (`DewRefBook`):
  /// checked on every use, not just the first, because a document back from the back-forward cache still has its own
  /// registry and would otherwise give out numbers another document had meanwhile. Each node keeps its number for as long
  /// as the document lives; `spans` are the numbers this document gave, so a ref can be told apart from another's.
  static func refRegistry(start: Int) -> String {
    #"""
    const R = self.__dew || (self.__dew = { doc: Date.now().toString(36) + Math.random().toString(36).slice(2, 10),
      next: \#(start), spans: [], refs: new Map(), nodes: new WeakMap() });
    if (R.next < \#(start)) R.next = \#(start);
    const refOf = el => {
      let n = R.nodes.get(el);
      if (n === undefined) {
        n = R.next++;
        const last = R.spans[R.spans.length - 1];
        if (last && last[1] === n) last[1] = n + 1; else R.spans.push([n, n + 1]);
        R.nodes.set(el, n);
        R.refs.set(n, new WeakRef(el));
      }
      return n;
    };
    """#
  }

  /// A card number in a field the page doesn't mark with `autocomplete`: by the field's name or id (card / cc number,
  /// credit card), or by its value (13 to 19 digits that pass the Luhn check). Shared by the snapshot's and `dew picked`'s
  /// scripts. A long number that happens to pass Luhn (an IMEI, some order or library-card numbers) is masked too: the
  /// trade-off is a hidden number now and then, never a card number shown.
  static let cardFieldRule = #"""
    const cardNumber = v => {
      const d = (v || '').replace(/[ -]/g, '');
      if (!/^\d{13,19}$/.test(d)) return false;
      let sum = 0;
      for (let i = d.length - 1, alt = false; i >= 0; i--, alt = !alt) { let n = +d[i]; if (alt) { n *= 2; if (n > 9) n -= 9; } sum += n; }
      return sum % 10 === 0;
    };
    const cardField = el => el.tagName === 'INPUT'
      && (/card.?num|cc.?num|credit.?card/i.test((el.name || '') + ' ' + (el.id || '')) || cardNumber(el.value));
    """#

  /// Text drawn masked, as dots: `masked(el)` and `textOf(el, limit)`, innerText with masked runs as ••••. Shared by the
  /// page scripts below and `dew picked`'s, so a secret shown as dots is one everywhere.
  static let maskedText = #"""
    // Text drawn masked, as dots (-webkit-text-security, inherited: a PIN field, an account number shown as ••••): what
    // it says never leaves the page, as a value, a name or text.
    const maskedStyle = s => { const v = s.webkitTextSecurity || s.getPropertyValue('-webkit-text-security') || ''; return v !== '' && v !== 'none'; };
    const masks = new Map(), drawnBoxes = new Map();
    const maskedStyleOf = el => el.ownerDocument.defaultView.getComputedStyle(el);
    const masked = el => { let m = masks.get(el); if (m === undefined) { m = maskedStyle(maskedStyleOf(el)); masks.set(el, m); } return m; };
    const drawn = el => {
      let d = drawnBoxes.get(el);
      if (d === undefined) { d = !el.checkVisibility || el.checkVisibility({ visibilityProperty: true }) || maskedStyleOf(el).display === 'contents'; drawnBoxes.set(el, d); }
      return d;
    };
    // innerText, with masked text as ••••. Its text runs are looked at only as far as `limit` characters of what it shows
    // need (a name shows 80; a run innerText leaves out doesn't count), and whether a run is drawn only once one is
    // masked: most names have none.
    const textOf = (el, limit = 400) => {
      const text = el.innerText !== undefined ? el.innerText : el.textContent;
      if (!text || !/\S/.test(text)) return text || '';
      if (masked(el)) return '••••';
      // innerText collapses white space: so does the comparison.
      const shown = text.replace(/\s+/g, ' '), head = limit === Infinity ? '' : shown.slice(0, limit * 4);
      const said = n => n.data.replace(/\s+/g, ' ').trim();
      const walker = el.ownerDocument.createTreeWalker(el, NodeFilter.SHOW_TEXT);
      const runs = [];
      let seen = 0, hit = false;
      for (let n = walker.nextNode(); n && seen <= limit; n = walker.nextNode()) {
        const p = n.parentElement;
        // A text area's text is what it holds, not text innerText gives.
        if (!p || p.tagName === 'TEXTAREA' || !/\S/.test(n.data)) continue;
        const m = masked(p);
        // Any masked run counts (its text may show transformed, uppercase say, so it can't be looked up in innerText);
        // the rebuild below leaves out the runs that aren't drawn.
        hit = hit || m;
        runs.push([n, p, m]);
        if (limit === Infinity || head.includes(said(n))) seen += said(n).length;
      }
      if (!hit) return text;
      const parts = [];
      for (const [n, p, m] of runs) {
        if (!drawn(p)) continue;
        if (!m) parts.push(n.data); else if (parts[parts.length - 1] !== '••••') parts.push('••••');
      }
      return parts.join(' ');
    };
    """#

  /// What the page scripts share: roles, names, values and states the way the accessibility tree would give them (near
  /// enough), and points through frames and shadow roots.
  static let pageHelpers = #"""
    // Never half of an emoji: a lone surrogate doesn't survive the trip back as JSON.
    const clip = (s, n) => { s = String(s == null ? '' : s).replace(/\s+/g, ' ').trim(); if (s.length <= n) return s; const t = s.slice(0, n - 1); return (/[\uD800-\uDBFF]$/.test(t) ? t.slice(0, -1) : t) + '…'; };
    const styleOf = el => el.ownerDocument.defaultView.getComputedStyle(el);
    \#(maskedText)
    const INPUT_ROLES = { button: 'button', submit: 'button', reset: 'button', image: 'button', file: 'button', color: 'button',
      checkbox: 'checkbox', radio: 'radio', range: 'slider', number: 'spinbutton', search: 'searchbox' };
    const CONTROL_ROLES = new Set(['button', 'link', 'checkbox', 'radio', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
      'option', 'switch', 'combobox', 'listbox', 'textbox', 'searchbox', 'slider', 'spinbutton', 'treeitem']);
    const roleOf = el => {
      const explicit = (el.getAttribute('role') || '').trim().split(/\s+/)[0];
      if (explicit) return explicit;
      switch (el.tagName) {
        case 'A': case 'AREA': return el.hasAttribute('href') ? 'link' : '';
        case 'BUTTON': case 'SUMMARY': return 'button';
        case 'INPUT': return INPUT_ROLES[(el.type || 'text').toLowerCase()] || 'textbox';
        case 'TEXTAREA': return 'textbox';
        case 'SELECT': return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
        case 'OPTION': return 'option';
      }
      if (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable)) return 'textbox';
      return '';
    };
    // Controls that say what they hold when they're inside a label naming something else.
    const EMBEDDED = 'select, textarea, input, [role=listbox], [role=combobox], [role=textbox], [role=searchbox], [role=slider], [role=spinbutton]';
    // A label's text as the name of `self`: a control inside it says what it holds (a list its pick, a box its text), not
    // every option a list has (innerText gives them all), and `self` says nothing (the accessible-name rule for controls
    // embedded in a label). A label holding no other control, and not a list it names, is its innerText, as before
    // (innerText leaves out what a field holds, not a list's options; and gives a hidden label's text).
    const labelText = (l, self) => {
      const others = l.querySelectorAll ? [...l.querySelectorAll(EMBEDDED)].some(k => k !== self) : false;
      const list = !!self && (self.tagName === 'SELECT' || /^(listbox|combobox)$/.test(roleOf(self))) && composedContains(l, self) && self.tagName !== 'INPUT';
      if (!others && !list) return textOf(l);
      if (masked(l)) return '••••';
      const parts = [];
      const walk = n => {
        for (const k of n.childNodes) {
          if (k.nodeType === 3) { parts.push(k.data); continue; }
          if (k.nodeType !== 1 || k === self || /^(SCRIPT|STYLE|TEMPLATE|NOSCRIPT)$/.test(k.tagName) || !drawn(k)) continue;
          const block = !styleOf(k).display.startsWith('inline');
          if (k.matches(EMBEDDED)) {
            const role = roleOf(k);
            let v = valueOf(k, role);
            if (v === undefined && (role === 'listbox' || role === 'combobox')) {
              const o = k.querySelector('[role=option][aria-selected=true]');
              v = o ? textOf(o, 80) : role === 'combobox' ? textOf(k, 80) : '';
            }
            parts.push(' ' + (v || '') + ' ');
          } else if (k.querySelector(EMBEDDED)) {
            if (block) parts.push(' ');
            if (masked(k)) parts.push('••••'); else walk(k);
            if (block) parts.push(' ');
          } else {
            parts.push(block ? ' ' + textOf(k) + ' ' : textOf(k));
          }
        }
      };
      walk(l);
      return parts.join('');
    };
    // Tooltip text a page keeps in an attribute once its tooltip script takes `title` away (Bootstrap's, Tippy's).
    const TOOLTIP_ATTRS = ['data-bs-original-title', 'data-original-title', 'data-tippy-content', 'data-tooltip'];
    const nameOf = (el, role) => {
      const doc = el.ownerDocument, tag = el.tagName;
      const by = el.getAttribute('aria-labelledby');
      let n = by ? by.split(/\s+/).map(id => { const t = doc.getElementById(id); return !t ? '' : t === el ? textOf(t) : labelText(t, el); }).join(' ') : '';
      n = n || el.getAttribute('aria-label') || '';
      const field = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';
      if (!n.trim() && field && el.labels && el.labels.length) {
        // The labels that are drawn, when one is: a hidden one's words aren't on the page.
        const all = [...el.labels], shown = all.filter(drawn);
        n = (shown.length ? shown : all).map(l => labelText(l, el)).join(' ');
      }
      if (!n.trim() && tag === 'INPUT' && ['button', 'submit', 'reset'].includes(el.type)) n = el.value || (el.type === 'submit' ? 'Submit' : el.type === 'reset' ? 'Reset' : '');
      if (!n.trim() && ((tag === 'INPUT' && el.type === 'image') || tag === 'IMG' || tag === 'AREA')) n = el.alt || '';
      if (!n.trim() && !field && role !== 'textbox') n = textOf(el) || '';
      if (!n.trim() && !field) {
        const inner = el.querySelector && el.querySelector('img[alt], [aria-label], svg title');
        if (inner) n = inner.getAttribute('alt') || inner.getAttribute('aria-label') || inner.textContent || '';
      }
      n = n.trim() ? n : (el.getAttribute('title') || el.getAttribute('placeholder') || '');
      if (!n.trim() && checkable(el)) {
        // A checkbox the page draws next to a label that names nothing (TodoMVC's): that label.
        for (const s of [el.nextElementSibling, el.previousElementSibling]) {
          if (!n.trim() && s && s.tagName === 'LABEL' && !s.control) n = textOf(s);
        }
      }
      if (n.trim() || field) return clip(n, 80);
      // Nothing else names a button or an icon: what the page shows on hover or says to describe it. Never a field's (a
      // hint or an error isn't its label), and never guessed from class names or file names.
      if (el.querySelector) {
        const titled = el.querySelector('[title]');
        if (titled) n = titled.getAttribute('title') || '';
      }
      for (const a of TOOLTIP_ATTRS) if (!n.trim()) n = el.getAttribute(a) || '';
      const described = el.getAttribute('aria-describedby');
      if (!n.trim() && described) n = described.split(/\s+/).map(id => { const t = doc.getElementById(id); return t && t !== el ? textOf(t) : ''; }).join(' ');
      if (!n.trim()) {
        // A tooltip in it or right after it.
        const tip = (el.querySelector && el.querySelector('[role=tooltip]')) || (el.nextElementSibling && el.nextElementSibling.matches('[role=tooltip]') ? el.nextElementSibling : null);
        if (tip) n = textOf(tip);
      }
      return clip(n, 80);
    };
    // A checkbox or radio the page draws itself, its own input hidden: transparent over the page's drawing (GOV.UK's
    // radios, TodoMVC's toggles), clipped or 1px for screen readers, off the page, or display:none, with a label that
    // shows. A click on what shows still toggles it, so the snapshot lists it (`standIns`) and a click on its ref lands
    // there. Hidden along with its label, it stays left out.
    const checkable = el => el.tagName === 'INPUT' && /^(checkbox|radio)$/i.test(el.type || '');
    const clippedAway = s => ((s.position === 'absolute' || s.position === 'fixed') && !!s.clip && s.clip !== 'auto')
      || /inset\(\s*50%|circle\(\s*0(px)?\s*(at|\))/.test(s.clipPath || '');
    const onPage = (e, r) => { const w = e.ownerDocument.defaultView; return r.right + w.scrollX > 0 && r.bottom + w.scrollY > 0; };
    // A box big enough to show anything: the one size every test here uses.
    const sized = r => r.width > 1 && r.height > 1;
    // Not drawn as itself: what the snapshot's walk leaves out, for an input.
    const ownHidden = (el, s, r) => s.display === 'none' || s.visibility !== 'visible' || parseFloat(s.opacity) === 0
      || !sized(r) || clippedAway(s) || !onPage(el, r);
    // Not drawn, by itself or by a box around it.
    const unseen = (el, s, r) => ownHidden(el, s, r) || (!!el.checkVisibility && !el.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
    const shownBox = e => {
      const r = e.getBoundingClientRect();
      return sized(r) && onPage(e, r) && (!e.checkVisibility || e.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
    };
    // Where a click on a hidden checkbox or radio should land, best first: the input itself while it takes clicks where
    // it is (transparent at its full size, over what the page draws; whether a click there reaches it is for a hit test
    // to say), then each label of it that shows. Empty: nothing of it shows, or it has labels and none of them shows
    // (hidden along with its label, or hidden from assistive tech). The input with no label at all counts only when
    // something names it: a transparent box no one names may be a trap for bots ("leave this unchecked").
    const standIns = el => {
      const s = styleOf(el), r = el.getBoundingClientRect(), parent = el.parentElement;
      // A label the page hides from assistive tech (an ad's state machine of radios) doesn't count.
      const labels = [...(el.labels || [])], shown = labels.filter(l => shownBox(l) && !l.closest('[aria-hidden=true]'));
      // The cheap tests first: naming it is the dearest.
      const itself = s.display !== 'none' && s.visibility === 'visible' && sized(r) && !clippedAway(s) && onPage(el, r)
        && (labels.length ? shown.length > 0 : true)
        && (!parent || !parent.checkVisibility || parent.checkVisibility({ opacityProperty: true, visibilityProperty: true }))
        && (labels.length > 0 || !!nameOf(el, roleOf(el)).trim());
      return itself ? [el, ...shown] : shown;
    };
    // Whether a click on `hit` reaches `el`: it's `el` or in it, or in a label of it and not in another control there (a
    // link in "I agree to the terms").
    const landsOn = (hit, el) => {
      if (!hit) return false;
      if (composedContains(el, hit) || hit.control === el) return true;
      const label = hit.closest ? hit.closest('label') : null;
      if (!label || label.control !== el) return false;
      const other = hit.closest('a[href], button, input, select, textarea, [role=button], [role=link]');
      return !other || other === el || !label.contains(other);
    };
    // Where a click on `target` (`el`, or a label of it) reaches `el`: the first of nine points of the part of its box
    // inside `clip` (viewport coordinates; `ox`, `oy` where its document starts) that a hit test says lands on it, or
    // what's there instead (`cover`, at `at`; none when no part of it is inside). The snapshot, `dew elements` and the
    // ref lookup all ask this.
    const HIT_POINTS = [[0.5, 0.5], [0.25, 0.5], [0.75, 0.5], [0.5, 0.25], [0.5, 0.75], [0.15, 0.15], [0.85, 0.85], [0.15, 0.85], [0.85, 0.15]];
    const hitPoint = (el, target, ox, oy, clip) => {
      const b = target.getBoundingClientRect();
      const l = Math.max(clip.l, ox + b.left), t = Math.max(clip.t, oy + b.top), r = Math.min(clip.r, ox + b.right), btm = Math.min(clip.b, oy + b.bottom);
      let cover;
      if (r <= l || btm <= t) return { cover };
      for (const [fx, fy] of HIT_POINTS) {
        const px = l + (r - l) * fx, py = t + (btm - t) * fy;
        const hit = deepHit(px, py);
        if (landsOn(hit, el)) return { x: px, y: py };
        if (!cover) cover = { hit, at: Math.round(px) + ',' + Math.round(py) };
      }
      return { cover };
    };
    const viewportClip = () => ({ l: 0, t: 0, r: innerWidth, b: innerHeight });
    // A label of `el` with no other control in it: one that shows takes a click for it, without a hit test (one costs a
    // millisecond on a page with thousands of transparent inputs, each a layer of its own).
    const plainLabel = (l, el) => l !== el && [...l.querySelectorAll('a[href], button, input, select, textarea, [role=button], [role=link]')].every(k => k === el);
    // A modal dialog open on the page (`:modal`, looked for once): a label outside it is behind it, so the shortcut above
    // isn't taken for it and a hit test says. A page's own overlay that isn't a modal dialog isn't seen this way.
    let modalSeen, modalOpen = null;
    const outsideNoModal = l => {
      if (modalSeen === undefined) { try { modalOpen = document.querySelector(':modal'); } catch (e) {} modalSeen = true; }
      return !modalOpen || composedContains(modalOpen, l);
    };
    // A field whose value is a secret: a password, one masked like one with CSS (-webkit-text-security, which Chromium's
    // own page model redacts too; an editable box's too), or one the page marks as a password, a one-time code or card
    // details (the autocomplete rule `dew picked` uses).
    \#(cardFieldRule)
    const secretField = el => (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password')
      || /(^|\s)(current-password|new-password|one-time-code|cc-[a-z-]+)(\s|$)/i.test(el.getAttribute('autocomplete') || '')
      || cardField(el)
      || masked(el);
    const valueOf = (el, role) => {
      const tag = el.tagName;
      if (tag === 'INPUT') {
        const t = (el.type || 'text').toLowerCase();
        if (['button', 'submit', 'reset', 'image', 'checkbox', 'radio', 'hidden'].includes(t)) return undefined;
        if (secretField(el)) return el.value ? '••••' : '';
        if (t === 'file') return clip([...(el.files || [])].map(f => f.name).join(', '), 80);
        return clip(el.value, 80);
      }
      if (tag === 'TEXTAREA') return secretField(el) ? (el.value ? '••••' : '') : clip(el.value, 120);
      if (tag === 'SELECT') return clip([...el.selectedOptions].map(o => o.label || o.text).join(', '), 80);
      if (role === 'textbox' && el.isContentEditable) return secretField(el) ? (textOf(el).trim() ? '••••' : '') : clip(textOf(el), 120);
      const v = el.getAttribute('aria-valuetext') || el.getAttribute('aria-valuenow');
      return v === null ? undefined : clip(v, 40);
    };
    // A drop-down list's choices, as a person picks them (`dew select` takes their text): a <select>'s (in option groups
    // too; not the hidden ones), or a custom list's `role=option`s while it's closed, from the listbox it controls or
    // owns (aria-controls, aria-owns) or holds, when that is in the page. An open one's options are listed as controls
    // with refs of their own, so they aren't said twice. Nothing from a list drawn masked. At most 40 (`DewSnapshot.optionsShown`);
    // `om` counts the rest.
    const optionsOf = (el, role) => {
      if (masked(el)) return undefined;
      let found;
      if (el.tagName === 'SELECT') {
        found = [...el.options].filter(o => !o.hidden)
          .map(o => ({ t: clip(o.label || o.text, 80), x: o.disabled || (o.parentElement && o.parentElement.tagName === 'OPTGROUP' && o.parentElement.disabled) }));
      } else if (role === 'combobox' || role === 'listbox') {
        const doc = el.ownerDocument, lists = [el];
        for (const attr of ['aria-controls', 'aria-owns']) {
          for (const id of (el.getAttribute(attr) || '').split(/\s+/)) { const l = id && doc.getElementById(id); if (l && !lists.includes(l)) lists.push(l); }
        }
        const opts = [];
        for (const l of lists) for (const o of l.querySelectorAll('[role=option]')) if (!opts.includes(o)) opts.push(o);
        if (!opts.length || opts.some(o => drawn(o) && o.getBoundingClientRect().height > 1)) return undefined;
        found = opts.map(o => ({ t: clip(o.getAttribute('aria-label') || o.textContent, 80), x: o.getAttribute('aria-disabled') === 'true' }));
      } else return undefined;
      const out = found.slice(0, 40).map(o => o.x ? o : { t: o.t });
      return { opts: out, more: found.length - out.length };
    };
    const statesOf = (el, active) => {
      const s = [], a = n => el.getAttribute(n), tag = el.tagName;
      if (el.checked === true || a('aria-checked') === 'true') s.push('checked');
      else if (el.indeterminate === true || a('aria-checked') === 'mixed') s.push('mixed');
      // Disabled by a <fieldset> round it too (`:disabled`), as the browser has it.
      if (el.disabled === true || (el.matches && el.matches(':disabled')) || a('aria-disabled') === 'true') s.push('disabled');
      const expanded = a('aria-expanded');
      if (expanded === 'true') s.push('expanded');
      else if (expanded === 'false') s.push('collapsed');
      else if (tag === 'SUMMARY' && el.parentElement && el.parentElement.tagName === 'DETAILS') s.push(el.parentElement.open ? 'expanded' : 'collapsed');
      if ((tag === 'OPTION' && el.selected) || a('aria-selected') === 'true') s.push('selected');
      if (a('aria-pressed') === 'true') s.push('pressed');
      if (el.required === true || a('aria-required') === 'true') s.push('required');
      if (el.readOnly === true && (tag === 'INPUT' || tag === 'TEXTAREA')) s.push('readonly');
      if (el === active) s.push('focused');
      return s;
    };
    const deepActive = () => {
      let a = document.activeElement;
      for (let i = 0; a && i < 20; i++) {
        if (a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
        else if ((a.tagName === 'IFRAME' || a.tagName === 'FRAME') && a.contentDocument && a.contentDocument.activeElement) a = a.contentDocument.activeElement;
        else break;
      }
      return a;
    };
    // Where a frame's content starts, in its parent's viewport.
    const contentOrigin = fe => {
      const r = fe.getBoundingClientRect(), cs = styleOf(fe);
      return { x: r.left + fe.clientLeft + parseFloat(cs.paddingLeft), y: r.top + fe.clientTop + parseFloat(cs.paddingTop) };
    };
    // How far an element's document is from the page's viewport; null when its document isn't in the page any more.
    const frameOffset = el => {
      let x = 0, y = 0, win = el.ownerDocument.defaultView;
      for (let i = 0; win && win !== window && i < 20; i++) {
        const fe = win.frameElement;
        if (!fe || !fe.isConnected) return null;
        const o = contentOrigin(fe);
        x += o.x; y += o.y;
        win = fe.ownerDocument.defaultView;
      }
      return win === window ? { x, y } : null;
    };
    // What a click at a viewport point lands on: into open shadow roots and frames Dew can see into.
    const deepHit = (x, y) => {
      let el = document.elementFromPoint(x, y), ox = 0, oy = 0;
      for (let i = 0; el && i < 30; i++) {
        if (el.shadowRoot) {
          const inner = el.shadowRoot.elementFromPoint(x - ox, y - oy);
          if (inner && inner !== el) { el = inner; continue; }
        }
        if ((el.tagName === 'IFRAME' || el.tagName === 'FRAME') && el.contentDocument) {
          const o = contentOrigin(el);
          ox += o.x; oy += o.y;
          const inner = el.contentDocument.elementFromPoint(x - ox, y - oy);
          if (inner) { el = inner; continue; }
        }
        break;
      }
      return el;
    };
    const composedContains = (el, node) => {
      for (let n = node; n; n = n.parentNode || n.host) if (n === el) return true;
      return false;
    };
    const describe = el => {
      if (!el) return 'something';
      let d = el.tagName.toLowerCase();
      if (el.id) d += '#' + el.id;
      else if (typeof el.className === 'string' && el.className.trim()) d += '.' + el.className.trim().split(/\s+/).slice(0, 2).join('.');
      const t = clip(el.getAttribute('aria-label') || textOf(el), 40);
      return t ? d + ' ' + JSON.stringify(t) : d;
    };
    const labelOf = el => { const role = roleOf(el) || el.tagName.toLowerCase(); const name = nameOf(el, role); return name ? role + ' ' + JSON.stringify(name) : role; };
    const shortURL = href => {
      try {
        const u = new URL(href, location.href);
        if (u.protocol === 'javascript:') return '';
        // A place in this document is its #fragment; elsewhere on this site, its path.
        if (u.href.split('#')[0] === location.href.split('#')[0] && u.hash) return clip(u.hash, 60);
        return clip(u.origin === location.origin && u.origin !== 'null' ? u.pathname + u.search + u.hash : u.href, 60);
      } catch (e) { return clip(href, 80); }
    };
    """#

  /// The page model `DewSnapshot` reads: what's shown, in document order, with landmarks and frames holding what's in
  /// them. One walk over the DOM, flat tree (open shadow roots, slots) and frames Dew can see into, reading each element's
  /// computed style and box once; hidden text (`display:none`, `visibility:hidden`, transparent, zero-size or clipped
  /// away, off the page) is left out. `prev`: refs whose fate `--diff` asks about.
  static func snapshotScript(start: Int, all: Bool, previous: [Int]) -> String {
    #"""
    ((all, prev) => {
      const t0 = performance.now();
      \#(refRegistry(start: start))
      \#(pageHelpers)
      const items = [], vw = innerWidth, vh = innerHeight, active = deepActive();
      let visited = 0, texts = 0, topControls = 0;
      // Off-screen boxes skipped without looking inside (viewport only): what's in them is off screen too, unless it's
      // positioned out of them, which the hit tests at the end find.
      const pruned = new Set();
      const MAX_TEXTS = 3000;
      // A <select>'s options are said on its own line (`optionsOf`), a list box's too.
      const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK', 'TITLE', 'OPTION', 'OPTGROUP']);
      const LANDMARKS = new Set(['banner', 'navigation', 'main', 'complementary', 'contentinfo', 'search', 'region', 'form', 'dialog', 'alertdialog']);
      const SECTIONING = new Set(['ARTICLE', 'ASIDE', 'MAIN', 'NAV', 'SECTION']);
      const landmarkOf = el => {
        let role = (el.getAttribute('role') || '').trim().split(/\s+/)[0];
        const tag = el.tagName, named = el.getAttribute('aria-label') || el.getAttribute('aria-labelledby');
        if (!role) {
          if (tag === 'MAIN') role = 'main';
          else if (tag === 'NAV') role = 'navigation';
          else if (tag === 'ASIDE') role = 'complementary';
          else if (tag === 'SEARCH') role = 'search';
          else if (tag === 'DIALOG') role = el.open ? 'dialog' : '';
          else if (tag === 'HEADER' || tag === 'FOOTER') {
            let scoped = false;
            for (let p = el.parentElement; p; p = p.parentElement) if (SECTIONING.has(p.tagName)) { scoped = true; break; }
            role = scoped ? '' : tag === 'HEADER' ? 'banner' : 'contentinfo';
          } else if ((tag === 'SECTION' || tag === 'FORM') && named) role = tag === 'SECTION' ? 'region' : 'form';
        }
        if (!LANDMARKS.has(role) || ((role === 'region' || role === 'form') && !named)) return null;
        return { role, name: named ? nameOf(el, role) : '' };
      };
      let pending = '', pendingDepth = 0;
      const flush = () => {
        const t = clip(pending, 200);
        pending = '';
        if (t && texts < MAX_TEXTS) { texts++; items.push({ k: 't', d: pendingDepth, name: t }); }
      };
      const kids = node => {
        if (node.shadowRoot) return node.shadowRoot.childNodes;
        if (node.tagName === 'SLOT') { const a = node.assignedNodes({ flatten: true }); if (a.length) return a; }
        return node.childNodes;
      };
      // c: depth, clip box (viewport coordinates), frame offset, mode (0 all, 1 inside a control: no text or headings,
      // 2 inside a heading: no text), whether the parent's text shows, whether the parent has a pointer cursor.
      const walkKids = (node, c) => {
        for (const k of kids(node)) {
          if (k.nodeType === 1) visit(k, c);
          else if (k.nodeType === 3 && c.mode === 0 && c.textShows) {
            const data = c.masked && /\S/.test(k.data) ? '••••' : k.data;
            if (/^\s*$/.test(data)) { if (pending) pending += ' '; }
            else { if (!pending) pendingDepth = c.depth; pending += data; }
          }
        }
      };
      // A checkbox or radio the page draws itself (`standIns`): listed where its input is in the document, when what a
      // click would land on shows on screen and a hit test there reaches it (off screen, with `all`, without one).
      // `labelsOnly`: its own box is hidden by one around it (an input in a screen-reader-only or display:none span),
      // so only its labels count, and it's listed where its label is.
      const visitHiddenCheckable = (el, c, labelsOnly) => {
        if (listed.has(el)) return;
        // Off screen, it and its labels (the viewport only): nothing more to look at, as the walk prunes a box.
        const inClip = e => { const b = e.getBoundingClientRect(), x0 = b.left + c.ox, y0 = b.top + c.oy; return x0 + b.width > c.clip.l && y0 + b.height > c.clip.t && x0 < c.clip.r && y0 < c.clip.b; };
        if (!all && !inClip(el) && ![...(el.labels || [])].some(inClip)) return;
        let shows = false, inView = false;
        const stands = standIns(el).filter(s => !labelsOnly || s !== el);
        // On screen, a plain label (`plainLabel`) settles it; any other stand-in, a hit test: the input itself may be
        // covered, and a label that's all link (`<label for=x><a href>terms</a></label>`) takes no click for it.
        const seenNow = stands.filter(inClip);
        if (seenNow.some(s => plainLabel(s, el) && outsideNoModal(s))) shows = inView = true;
        else for (const s of stands) {
          const seen = seenNow.includes(s);
          if (!seen && !all) continue;
          if (seen && hitPoint(el, s, c.ox, c.oy, c.clip).x === undefined) continue;
          shows = true;
          if (seen) { inView = true; break; }
        }
        if (!shows) return;
        flush();
        if (el.ownerDocument === document) topControls++;
        const role = roleOf(el);
        const item = { k: 'c', d: c.depth, ref: refOf(el), role, name: nameOf(el, role), st: statesOf(el, active) };
        if (!inView) item.off = true;
        items.push(item);
        listed.set(el, item);
      };
      // Controls listed in this walk, with their items.
      const listed = new Map();
      const visit = (el, c) => {
        visited++;
        const tag = el.tagName;
        if (SKIP.has(tag)) return;
        const style = styleOf(el), display = style.display;
        if (checkable(el) && ownHidden(el, style, el.getBoundingClientRect())) return visitHiddenCheckable(el, c);
        if (display === 'none' || style.contentVisibility === 'hidden') return;
        if (display === 'contents') return walkKids(el, { ...c, masked: maskedStyle(style) });
        // Transparent: so is everything in it.
        if (parseFloat(style.opacity) === 0) return;
        const r = el.getBoundingClientRect();
        const x0 = r.left + c.ox, y0 = r.top + c.oy, x1 = x0 + r.width, y1 = y0 + r.height;
        const clips = style.overflowX !== 'visible' || style.overflowY !== 'visible';
        // Clipped away: screen-reader-only text, a collapsed box.
        if (clips && (r.width <= 1 || r.height <= 1)) return;
        const inView = x1 > c.clip.l && y1 > c.clip.t && x0 < c.clip.r && y0 < c.clip.b;
        if (!all && !inView && r.width > 0 && r.height > 0 && style.position !== 'fixed' && style.position !== 'sticky') {
          flush();
          pruned.add(el);
          return;
        }
        const offPage = x1 + scrollX <= 0 || y1 + scrollY <= 0;
        const shows = style.visibility === 'visible' && r.width > 1 && r.height > 1 && !offPage && (all || inView);
        const block = !display.startsWith('inline');
        if (block || tag === 'BR') flush();
        const pointer = style.cursor === 'pointer';
        if (tag === 'IFRAME' || tag === 'FRAME') {
          if (!shows) return;
          flush();
          let doc = null;
          try { doc = el.contentDocument; } catch (e) {}
          const src = el.src || (doc && doc.URL) || 'about:blank';
          if (!doc || !doc.documentElement) {
            let origin = src;
            try { origin = new URL(src, location.href).origin; } catch (e) {}
            // Where it is, so the engine's model of it can be told from another frame of the same site.
            const box = [Math.round(x0), Math.round(y0), Math.round(r.width), Math.round(r.height)];
            items.push({ k: 'f', d: c.depth, url: origin, in: false, why: 'cross-origin', off: !inView || undefined, box });
            return;
          }
          items.push({ k: 'f', d: c.depth, url: shortURL(src), in: true, off: !inView || undefined });
          const o = contentOrigin(el);
          const fx = c.ox + o.x, fy = c.oy + o.y;
          const clipBox = { l: Math.max(c.clip.l, fx), t: Math.max(c.clip.t, fy), r: Math.min(c.clip.r, fx + el.clientWidth), b: Math.min(c.clip.b, fy + el.clientHeight) };
          visit(doc.body || doc.documentElement, { depth: c.depth + 1, clip: clipBox, ox: fx, oy: fy, mode: c.mode, textShows: false, pointer: false });
          flush();
          return;
        }
        const role = roleOf(el);
        const generic = !role && tag !== 'LABEL' && tag !== 'BODY' && tag !== 'HTML' &&
          (el.hasAttribute('onclick') || (el.tabIndex >= 0 && el.hasAttribute('tabindex')) || (pointer && !c.pointer));
        const control = !(tag === 'INPUT' && el.type === 'hidden') && (CONTROL_ROLES.has(role) || generic);
        const next = { depth: c.depth, clip: c.clip, ox: c.ox, oy: c.oy, mode: c.mode, textShows: shows, pointer, masked: maskedStyle(style) };
        if (control) {
          // Listed already by its label (a checkbox after it that a click at its own box doesn't reach): not twice.
          if (shows && !listed.has(el)) {
            flush();
            if (el.ownerDocument === document) topControls++;
            const item = { k: 'c', d: c.depth, ref: refOf(el), role: role || 'clickable', name: nameOf(el, role), st: statesOf(el, active) };
            const value = valueOf(el, role);
            if (value !== undefined) item.value = value;
            const options = optionsOf(el, role);
            if (options) { item.opts = options.opts; if (options.more) item.om = options.more; }
            if (role === 'link' && el.href) { const u = shortURL(el.href); if (u) item.url = u; }
            if (!inView) item.off = true;
            items.push(item);
            listed.set(el, item);
          }
          // What's in a button or link is its name; what's in a big clickable box still shows.
          if (!generic || clip(textOf(el), 81).length <= 80) next.mode = 1;
          walkKids(el, next);
          flush();
          return;
        }
        if (c.mode === 0 && (/^H[1-6]$/.test(tag) || role === 'heading')) {
          if (shows) {
            flush();
            const level = tag[0] === 'H' && tag.length === 2 ? +tag[1] : (+el.getAttribute('aria-level') || 2);
            items.push({ k: 'h', d: c.depth, lvl: level, name: clip(textOf(el), 120), off: !inView || undefined });
          }
          next.mode = 2;
          walkKids(el, next);
          flush();
          return;
        }
        const landmark = c.mode === 0 ? landmarkOf(el) : null;
        if (landmark) {
          flush();
          const at = items.length;
          items.push({ k: 'l', d: c.depth, role: landmark.role, name: landmark.name });
          next.depth = c.depth + 1;
          walkKids(el, next);
          flush();
          if (items.length === at + 1) items.pop();
          return;
        }
        // A label that says just what its control's line does (the control listed before it, or inside it; or the
        // checkbox right before a label that names nothing, as TodoMVC's): its text isn't said again.
        const ctl = tag !== 'LABEL' || c.mode !== 0 ? null : el.control
          || (el.previousElementSibling && checkable(el.previousElementSibling) ? el.previousElementSibling : null);
        // This label's own checkbox or radio, hidden by a box around it (a screen-reader-only or display:none span, one
        // off the page): a click on the label still toggles it, so it's listed by the label, before the label's words.
        // One before the label wasn't listed at its place; one after it is listed here unless its own place will list it
        // (drawn, and a click there reaches it). One inside the label is listed after its words.
        const own = !!ctl && el.control === ctl && checkable(ctl), inside = own && composedContains(el, ctl);
        if (own && !inside && !listed.has(ctl)) {
          if (ctl.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING) visitHiddenCheckable(ctl, c, true);
          else if (unseen(ctl, styleOf(ctl), ctl.getBoundingClientRect())) visitHiddenCheckable(ctl, c, false);
          else {
            // Drawn: its own place lists it if it's on screen and a click there reaches it, or, with `all`, if it's off
            // screen (no hit test there). Covered, or pruned off screen in a viewport snapshot: listed here.
            const b = ctl.getBoundingClientRect(), x0 = b.left + c.ox, y0 = b.top + c.oy;
            const seen = x0 + b.width > c.clip.l && y0 + b.height > c.clip.t && x0 < c.clip.r && y0 < c.clip.b;
            if (seen ? hitPoint(ctl, ctl, c.ox, c.oy, c.clip).x === undefined : !all) visitHiddenCheckable(ctl, c, true);
          }
        }
        let said = '';
        if (ctl && (listed.has(ctl) || composedContains(el, ctl))) {
          said = clip(el.control ? labelText(el, ctl) : textOf(el), 81);
          if (said && said.length <= 80 && said === (listed.has(ctl) ? listed.get(ctl).name : nameOf(ctl, roleOf(ctl)))) {
            flush();
            next.mode = 1;
          }
        }
        walkKids(el, next);
        if (block || next.mode !== c.mode) flush();
        if (inside && !listed.has(ctl)) visitHiddenCheckable(ctl, c, true);
        // Its control wasn't listed after all (nothing of it takes a click): the label's text is said.
        if (next.mode !== c.mode && !listed.has(ctl) && texts < MAX_TEXTS) { texts++; items.push({ k: 't', d: c.depth, name: said }); }
      };
      const top = { depth: 0, clip: { l: 0, t: 0, r: vw, b: vh }, ox: 0, oy: 0, mode: 0, textShows: false, pointer: false };
      visit(document.body || document.documentElement, top);
      flush();
      // Something on screen inside a skipped box (a fixed banner in an off-screen footer): its outermost box on screen
      // below the skipped one, added at the end.
      if (pruned.size) {
        const rescued = new Set();
        // Edges included: that's where fixed widgets sit.
        const at = [0.02, 0.2, 0.4, 0.6, 0.8, 0.98];
        for (const fx of at) for (const fy of at) {
          let below = null;
          for (let p = document.elementFromPoint(fx * vw, fy * vh); p; p = p.parentElement) {
            if (pruned.has(p)) { if (below) rescued.add(below); break; }
            const b = p.getBoundingClientRect();
            if (b.right > 0 && b.bottom > 0 && b.left < vw && b.top < vh) below = p;
          }
        }
        for (const el of rescued) { visit(el, top); flush(); }
      }
      const selector = 'a[href], button, input:not([type=hidden]), textarea, select, summary, [contenteditable=""], [contenteditable="true"], '
        + '[role=button], [role=link], [role=checkbox], [role=radio], [role=tab], [role=menuitem], [role=option], [role=switch], '
        + '[role=combobox], [role=textbox], [role=searchbox], [role=slider]';
      const more = all ? 0 : Math.max(0, document.querySelectorAll(selector).length - topControls);
      const alive = prev.filter(n => { const r = R.refs.get(n), el = r && r.deref(); return !!el && el.isConnected && !!frameOffset(el); });
      // Nodes the page has let go of: their numbers stay this document's (`spans`), their entries go.
      for (const [n, r] of R.refs) if (!r.deref()) R.refs.delete(n);
      return { doc: R.doc, next: R.next, url: location.href, title: document.title, viewport: [vw, vh], dpr: devicePixelRatio,
               scrollX: Math.round(scrollX), scrollY: Math.round(scrollY), scrollHeight: document.documentElement.scrollHeight, all, items, more, alive,
               visited, ms: Math.round((performance.now() - t0) * 10) / 10 };
    })(\#(all), \#(previous))
    """#
  }

  /// What the page says about ref `n` (`DewRefCheck.Facts`), scrolled into view first if it isn't: is it still in this
  /// document, shown, and what a click at its middle (or, if that's covered, another point of it) would land on. Makes
  /// no registry: a document that never numbered anything has no refs.
  static func refLookupScript(_ n: Int) -> String {
    #"""
    ((n) => {
      const R = self.__dew;
      if (!R) return { doc: null };
      \#(pageHelpers)
      const out = { doc: R.doc, next: R.next, owned: R.spans.some(s => n >= s[0] && n < s[1]) };
      const ref = R.refs.get(n), el = ref && ref.deref();
      if (!el) return out;
      out.label = labelOf(el);
      let off = el.isConnected ? frameOffset(el) : null;
      if (!off) return out;
      out.connected = true;
      const r0 = el.getBoundingClientRect();
      const shown = el.checkVisibility ? el.checkVisibility({ opacityProperty: true, visibilityProperty: true }) : true;
      // A checkbox or radio is clicked where it shows (`standIns`): itself when it's drawn, then a label of it (one
      // covering it, a box around it clipping it away); the input or a label when the page draws it itself.
      const targets = !checkable(el) ? (shown && r0.width >= 1 && r0.height >= 1 ? [el] : [])
        : unseen(el, styleOf(el), r0) ? standIns(el) : [el, ...standIns(el).filter(t => t !== el)];
      if (!targets.length) return out;
      out.visible = true;
      let cover = null, coverAt = null;
      for (const target of targets) {
        const r = target.getBoundingClientRect();
        const x = r.left + off.x, y = r.top + off.y;
        if (x < 0 || y < 0 || x + r.width > innerWidth || y + r.height > innerHeight) {
          target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          off = frameOffset(el) || off;
        }
        const point = hitPoint(el, target, off.x, off.y, viewportClip());
        if (point.x !== undefined) { out.x = point.x; out.y = point.y; return out; }
        if (!cover && point.cover) { cover = point.cover.hit; coverAt = point.cover.at; }
      }
      out.cover = describe(cover) + (coverAt ? ' at ' + coverAt : '');
      // What's hit holds it: it lets clicks through to what's around it.
      if (cover && composedContains(cover, el)) out.through = true;
      return out;
    })(\#(n))
    """#
  }

  /// Runs a page call that gives out refs (`snapshot`, `elements`) with the number to start from, and notes where it
  /// stopped, one at a time across the app: two at once on different pages would both start from the same number. One
  /// whose page doesn't answer isn't waited on past `refsWait`: the next starts `refsSkip` further on, past anything it
  /// could give.
  func givingRefs(_ call: @escaping @MainActor (_ start: Int) async throws -> Any?) async throws -> Any? {
    while let busy = refsBeingGiven {
      guard await within(Self.refsWait, { await busy.value; return true }) != nil else {
        refBook.saw(next: refBook.nextStart + Self.refsSkip)
        break
      }
      if refsBeingGiven == busy { refsBeingGiven = nil }
    }
    let start = refBook.nextStart
    let answer = AnswerBox()
    // Noted inside the call, so whoever waits on it reads the new count.
    let work = Task { @MainActor [self] in
      answer.value = try await call(start)
      if let next = ((answer.value as? [String: Any])?["next"] as? NSNumber)?.intValue { refBook.saw(next: next) }
    }
    let mine = Task { @MainActor in _ = try? await work.value }
    refsBeingGiven = mine
    defer { if refsBeingGiven == mine { refsBeingGiven = nil } }
    try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    return answer.value
  }

  @MainActor final class AnswerBox { var value: Any? }

  static let refsWait: Double = 3
  static let refsSkip = 100_000

  /// Where ref `@n` is, checked: refused when it's stale (another document, gone, hidden) or covered (`DewRefCheck`).
  func refPoint(_ n: Int, page: TabSummary, browser: any BrowserHandle) async throws -> (x: Double, y: Double, label: String) {
    let answer = try await evaluateInDewWorld(browser, Self.refLookupScript(n)) as? [String: Any] ?? [:]
    let facts = DewRefCheck.Facts(json: answer)
    if facts.document != nil { refBook.saw(next: facts.next) }
    switch DewRefCheck.verdict(ref: n, facts: facts, book: refBook) {
    case .target(let x, let y, let label): return (x, y, label)
    case .refused(let message): throw Failure(message)
    }
  }

  // MARK: Snapshot

  static let defaultMaxChars = 20_000
  static let snapshotMinChars = 100

  func snapshot(_ args: DewArguments) async throws -> Output {
    let page = try tab(args[option: "tab"], popups: true)
    if let warning = try readErrorCard(page) { return warning }
    try await requireAgentAccess(to: page)
    let browser = try await browser(page)
    var maxChars = Self.defaultMaxChars
    if let text = args[option: "max-chars"] {
      guard let number = DewArguments.number(text), number >= Double(Self.snapshotMinChars) else {
        throw Failure("--max-chars needs a number of characters, \(Self.snapshotMinChars) or more", code: 2)
      }
      maxChars = Int(number)
    }
    let previous = lastSnapshots[Self.snapshotKey(page)]
    let asked = previous.map { $0.items.compactMap(\.ref) } ?? []
    // The pop-ups open over the page are said after it: they're pages of their own (`--tab popup-<id>`).
    return notingOpenPopups(try await answering(page) { [self] in
      let answer = try await givingRefs { [self] start in
        try await evaluateInDewWorld(browser, Self.snapshotScript(start: start, all: args.has("all"), previous: asked))
      }
      guard let json = answer as? [String: Any], let scripted = DewSnapshot(json: json) else { throw Failure("the page has no document yet") }
      let snapshot = await fillingEngineFrames(scripted, page.id, browser)
      // What's kept for closed pages goes (a big page's snapshot isn't small).
      if let app = try? app {
        lastSnapshots = lastSnapshots.filter { UUID(uuidString: String($0.key.prefix(36))).flatMap { app.tab($0) } != nil }
        engineFramesQuietUntil = engineFramesQuietUntil.filter { app.tab($0.key) != nil && $0.value.until > Date() }
      }
      lastSnapshots[Self.snapshotKey(page)] = snapshot
      if args.has("diff") {
        let (text, diff) = snapshot.diffText(against: previous, maxChars: maxChars)
        if let diff {
          var data = snapshot.data(kept: [], dropped: 0)
          data["items"] = nil
          data["diff"] = DewSnapshot.data(diff)
          return Output(text, data: data)
        }
        let full = snapshot.text(maxChars: maxChars)
        var data = snapshot.data(kept: full.kept, dropped: full.dropped)
        data["diff"] = NSNull()
        return Output(text, data: data)
      }
      let full = snapshot.text(maxChars: maxChars)
      return Output(full.text, data: snapshot.data(kept: full.kept, dropped: full.dropped))
    }, on: page)
  }

  // MARK: Frames from the engine

  /// Tests: what `dew snapshot` is like without the engine's frames.
  static var engineFramesOff = false
  /// How long the engine's page model may take before the snapshot goes without it (it answers in well under 100 ms on
  /// a big page; a frame whose renderer is stuck holds it up), and how long a page that didn't answer isn't asked again.
  static let engineFramesWait: Double = 1
  static let engineFramesQuiet: TimeInterval = 60

  /// `snapshot` with what's in the frames the page script couldn't see into (another origin's), from Chromium's
  /// Annotated Page Content (`BrowserHandle.pageContent`, patch 0012). Only asked for when there is such a frame, so a
  /// page without one costs nothing more, and only on a website: the agent's access was asked for the page's site, and
  /// covers what's in its frames, but a page that isn't one (about:blank, data:, the agent's own) has no site to ask
  /// for, so another site's frame in it stays unread. Without the patch, or when the engine doesn't answer in time, the
  /// snapshot stays as the script made it (and that page isn't asked again for a minute).
  func fillingEngineFrames(_ snapshot: DewSnapshot, _ pageID: UUID, _ browser: any BrowserHandle) async -> DewSnapshot {
    guard !Self.engineFramesOff, snapshot.items.contains(where: { $0.kind == .frame && $0.seenInto == false }),
          let scheme = URL(string: snapshot.url)?.scheme?.lowercased(), scheme == "https" || scheme == "http",
          (try? app.runtime.engine.canReadPageContent) == true, browser.capabilities.canReadPageContent else { return snapshot }
    if let quiet = engineFramesQuietUntil[pageID], quiet.until > Date(), quiet.document == snapshot.document {
      return snapshot.sayingEngineDidntAnswer()
    }
    let began = Date()
    guard let reply = await within(Self.engineFramesWait, { try await browser.pageContent() }) else {
      engineFramesQuietUntil[pageID] = (Date().addingTimeInterval(Self.engineFramesQuiet), snapshot.document)
      return snapshot.sayingEngineDidntAnswer()
    }
    engineFramesQuietUntil[pageID] = nil
    guard let page = try? AnnotatedPage(proto: reply.proto) else { return snapshot }
    let mapping = Date()
    let view = DewSnapshot.EngineView(devicePixelRatio: snapshot.devicePixelRatio, scrollX: snapshot.scrollX, scrollY: snapshot.scrollY)
    var filled = snapshot.filling(DewSnapshot.engineFrames(page, all: snapshot.all, view: view))
    let done = Date()
    func ms(_ from: Date, _ to: Date) -> Double { (to.timeIntervalSince(from) * 10_000).rounded() / 10 }
    filled.engineCost = ["engineMs": (reply.engineMilliseconds * 10).rounded() / 10, "callMs": ms(began, mapping),
                         "mapMs": ms(mapping, done), "bytes": Double(reply.proto.count)]
    return filled
  }

  // MARK: Settled

  /// Waits for a page to go quiet after a command (`--settled`). Begun before the command's input, so the requests it
  /// starts are seen; `finish` waits. `ScriptedSettling` watches with DevTools events and page observers; an engine signal
  /// (Chrome's `PageStabilityMonitor` and a visual-state callback, through a CEF patch) could stand in for it here without
  /// the commands or `DewSettle.Report` changing.
  @MainActor protocol PageSettling: AnyObject {
    /// When the watch began (what the report's time counts from, and the default limit's start).
    var started: Date { get }
    /// Waits until the page is quiet or `deadline` passes, looking at least once.
    func finish(by deadline: Date) async throws -> DewSettle.Report
    /// Stops watching without waiting (the command failed before there was anything to wait for). `finish` does this too.
    func cancel()
    /// Whether it counted requests and DOM changes from when it began (a page too busy to answer at the start may have
    /// left either uncounted): only then does "0 requests, 0 DOM changes" mean nothing happened.
    func countedFromTheStart() async -> Bool
  }

  func beginSettling(_ summary: TabSummary, _ browser: any BrowserHandle) async throws -> any PageSettling {
    try await ScriptedSettling.begin(self, browser)
  }

  /// `output` with how the page settled, or exit 6 saying what was still going on (what the command did, it did; with
  /// `--json`, the command's data and the report as on success).
  func settled(_ output: Output, _ watch: any PageSettling, _ args: DewArguments, began: Date) async throws -> Output {
    let report = try await watch.finish(by: settleDeadline(args, began: began, watch: watch))
    guard report.settled else {
      var data = output.data as? [String: Any] ?? [:]
      data["settled"] = report.data
      throw Failure("\(output.text), but \(report.text)", code: 6, data: data)
    }
    var output = output
    output.text += "; " + report.text
    if var data = output.data as? [String: Any] {
      data["settled"] = report.data
      output.data = data
    }
    return output
  }

  /// `--settled` on a command that's done its part (and with navigation, waited for the load): watches from now. A
  /// `--timeout` covers the whole command from `began`, the load included (`DewSettle.deadline`).
  func settleAfter(_ args: DewArguments, _ summary: TabSummary, began: Date, _ output: Output) async throws -> Output {
    // A load that ended on an error card or a certificate warning: said, and nothing to settle (what's under it isn't
    // the page).
    if args.has("wait") || args.has("settled"), let noted = notingErrorCard(summary, output) { return noted }
    guard args.has("settled") else { return output }
    let browser = try await browser(summary)
    return try await answering(summary) { [self] in
      await wakeForSettling(summary, browser)
      return try await settled(output, try await beginSettling(summary, browser), args, began: began)
    }
  }

  /// When `--settled` gives up: the end of `--timeout` from the command's start, or 10 s after the watch began.
  func settleDeadline(_ args: DewArguments, began: Date, watch: any PageSettling) throws -> Date {
    DewSettle.deadline(timeout: args[option: "timeout"] == nil ? nil : try timeout(args), commandBegan: began,
                       watchBegan: watch.started, limit: Self.settleLimit)
  }

  /// Wakes a page before a wait on it, so its timers run at their pace and it draws, but never for long: a page whose
  /// main thread is stuck doesn't answer, and the wait's own looks will say so.
  func wakeForSettling(_ summary: TabSummary, _ browser: any BrowserHandle) async {
    _ = await within(3) { [self] in try await wake(summary, browser) }
  }

  static let settleLimit: TimeInterval = 10
  /// How long one look at the page may take before it counts as not answering.
  static let sampleDeadline: Double = 1

  /// `dew wait --settled`.
  func waitSettled(_ args: DewArguments) async throws -> Output {
    let began = Date()
    var page = try tab(args[option: "tab"], popups: true)
    let limit = try timeout(args)
    // A page on an error card or certificate warning: once it's done loading (Continue anyway, Try Again, a reload or
    // the card's own retry may be loading it again, with the card up until a page commits), said, and nothing to
    // settle; else what it loaded settles.
    if errorCard(on: page) != nil {
      page = try await waitForLoad(page, timeout: max(limit - Date().timeIntervalSince(began), 0.1))
      if let noted = notingErrorCard(page, Output("loaded: \(page.url?.absoluteString ?? "")",
                                                  data: ["id": page.id.uuidString, "url": orNull(page.url?.absoluteString)])) {
        return noted
      }
    }
    let browser = try await browser(page)
    return try await answering(page) { [self] in
      // Awake, so its timers run at their pace and it draws: a hidden page could look quiet too soon.
      await wakeForSettling(page, browser)
      let watch = try await beginSettling(page, browser)
      let report = try await watch.finish(by: settleDeadline(args, began: began, watch: watch))
      guard report.settled else { throw Failure(report.text, code: 6, data: report.data) }
      return Output(report.text, data: report.data)
    }
  }

  /// The page side of `--settled`: DOM changes, layout shifts, resources that finished and frames drawn, kept in Dew's
  /// world until the last wait on the page ends (`users`). Answers how long ago each happened (ms), so no clocks are compared.
  static func settleSampleScript(begin: Bool, window: TimeInterval) -> String {
    #"""
    ((begin, windowMs) => {
      let S = self.__dewSettle;
      if (!S) {
        const t = performance.now();
        S = self.__dewSettle = { muts: [], total: 0, last: t, shift: null, res: null, resources: 0, frame: null, raf: false, until: 0, users: 0, observers: [] };
        const mo = new MutationObserver(list => {
          const now = performance.now();
          S.last = now; S.total += list.length;
          for (let i = 0; i < list.length && i < 50; i++) S.muts.push(now);
          if (S.muts.length > 300) S.muts.splice(0, S.muts.length - 300);
        });
        mo.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
        S.observers.push(mo);
        try { const po = new PerformanceObserver(l => { for (const e of l.getEntries()) if (!e.hadRecentInput) S.shift = performance.now(); }); po.observe({ type: 'layout-shift' }); S.observers.push(po); } catch (e) {}
        try { const ro = new PerformanceObserver(l => { S.res = performance.now(); S.resources += l.getEntries().length; }); ro.observe({ type: 'resource' }); S.observers.push(ro); } catch (e) {}
      }
      if (begin) S.users++;
      // Gone by itself if no one asks for a while (a wait that never ended).
      clearTimeout(S.expiry);
      S.expiry = setTimeout(() => {
        if (self.__dewSettle !== S) return;
        S.observers.forEach(o => o.disconnect());
        delete self.__dewSettle;
      }, 15000);
      const now = performance.now();
      S.until = now + 2000;
      if (!S.raf) {
        S.raf = true;
        const tick = () => { S.frame = performance.now(); if (performance.now() < S.until) requestAnimationFrame(tick); else S.raf = false; };
        requestAnimationFrame(tick);
      }
      const ago = t => t === null ? -1 : now - t;
      return { hidden: document.hidden, total: S.total, resources: S.resources, recent: S.muts.filter(t => now - t <= windowMs).length,
               mutation: ago(S.last), shift: ago(S.shift), resource: ago(S.res), frame: ago(S.frame) };
    })(\#(begin), \#(Int(window * 1000)))
    """#
  }

  /// `body`'s answer, or nil when it fails or takes over `seconds`: a page whose main thread is stuck answers DevTools only
  /// when it's free, and a wait mustn't run past its limit for that. What's left carries on and is dropped.
  func within<T>(_ seconds: Double, _ body: @escaping @MainActor () async throws -> T) async -> T? {
    let race = Race<T?>()
    return (try? await withCheckedThrowingContinuation { continuation in
      race.continuation = continuation
      Task { @MainActor in
        do { race.finish(.success(try await body())) } catch { race.finish(.success(nil)) }
      }
      Task { @MainActor in
        try? await Task.sleep(for: .seconds(seconds))
        race.finish(.success(nil))
      }
    }) ?? nil
  }

  static let settleEndScript = """
    (() => { const S = self.__dewSettle; if (S && --S.users <= 0) { S.observers.forEach(o => o.disconnect()); clearTimeout(S.expiry); S.until = 0; delete self.__dewSettle; } })()
    """
}

/// A page that runs Dew's scripts in a world of Dew's own without DevTools: a WebKit page's content world
/// (`WebKitBrowserHandle.evaluateInDewWorld`). `--settled`'s page side runs there.
@MainActor protocol DewWorldScripting {
  /// `script`, an expression, in Dew's world in the main frame: the result's JSON (nil for undefined).
  func evaluateInDewWorld(_ script: String) async throws -> String?
}

extension WebKitBrowserHandle: DewWorldScripting {}

/// `PageSettling` from what JavaScript and DevTools can see: the page's `Network` events (from before the input on), and
/// observers in Dew's world for DOM changes, layout shifts and frames. Sampled every 50 ms until `DewSettle.pending` is
/// empty or the limit passes. A page without DevTools (WebKit) is looked at in its own world for Dew
/// (`DewWorldScripting`): the same observers, but no `Network` events, so requests still running aren't seen (only those
/// that finish, from resource timing) and the report says so.
@MainActor final class ScriptedSettling: DewCommands.PageSettling {
  let commands: DewCommands
  let browser: any BrowserHandle
  /// One look at the page in Dew's world: over DevTools, or in the page's own world for Dew.
  let look: @MainActor (String) async throws -> Any?
  let started = Date()
  var requests = DewSettle.Requests()
  var events: AnyObject?
  /// The page's `Network` events on for this wait (`DevToolsDomains`, shared with `dew network`), and whether that worked:
  /// the wait ends without waiting for the answer, and the domain is let go only once it's known to be held.
  var network: Task<Bool, Never>?
  var ended = false
  /// A sample still waiting on the page: the next one isn't asked for until it answers.
  var sampling = false
  var mutations = 0
  /// The page's DOM-change count when the watch began (before the command's input), when it answered.
  var mutationsAtBegin: Int?
  /// The same for the resources it saw finish: a page without `Network` events (WebKit) counts its requests by these.
  var resourcesAtBegin: Int?
  let rules = DewSettle.Rules()

  private init(_ commands: DewCommands, _ browser: any BrowserHandle, look: @escaping @MainActor (String) async throws -> Any?) {
    self.commands = commands
    self.browser = browser
    self.look = look
  }

  /// How a page is looked at: over DevTools when it has them, else in its own world for Dew; nil when it has neither.
  static func look(_ commands: DewCommands, _ browser: any BrowserHandle) -> (@MainActor (String) async throws -> Any?)? {
    if browser.capabilities.hasDevTools { return { [commands] in try await commands.evaluateInDewWorld(browser, $0) } }
    guard let world = browser as? any DewWorldScripting else { return nil }
    return { [commands] script in
      // The floor `evaluateInDewWorld` has over DevTools: nothing runs under an error card (what's under it isn't the page).
      try commands.refuseUnderErrorCard(browser)
      return try await world.evaluateInDewWorld(script).flatMap(DewPageJSON.parse)
    }
  }

  static func begin(_ commands: DewCommands, _ browser: any BrowserHandle) async throws -> ScriptedSettling {
    // Said at once: without a way to look, every look would fail and the wait would sit out its limit.
    guard let look = look(commands, browser) else {
      throw DewCommands.Failure("can't watch this page settle: Dew can't run its page scripts in it (no DevTools, and no world of Dew's own)")
    }
    let watch = ScriptedSettling(commands, browser, look: look)
    watch.events = browser.observeDevToolsEvents { [weak watch] method, params in
      guard let watch else { return }
      watch.requests.event(method, params, at: watch.elapsed)
    }
    if watch.events != nil {
      // Counted at once; a page too busy to answer the enable doesn't hold the wait up.
      let network = Task { @MainActor in (try? await DevToolsDomains.enable("Network", on: browser)) != nil }
      watch.network = network
      _ = await commands.within(DewCommands.sampleDeadline) { await network.value }
    }
    let rules = watch.rules
    let first = await commands.within(DewCommands.sampleDeadline) {
      try await look(DewCommands.settleSampleScript(begin: true, window: rules.domWindow)) as? [String: Any]
    }
    // The count from here: what the command's input changes at once (a click's handler) happens before the first look
    // in `finish`, and is the command's doing.
    watch.mutationsAtBegin = ((first ?? nil)?["total"] as? NSNumber)?.intValue
    watch.resourcesAtBegin = ((first ?? nil)?["resources"] as? NSNumber)?.intValue
    return watch
  }

  var elapsed: TimeInterval { Date().timeIntervalSince(started) }

  func countedFromTheStart() async -> Bool {
    guard mutationsAtBegin != nil, let network else { return false }
    return await network.value
  }

  func finish(by deadline: Date) async throws -> DewSettle.Report {
    defer { end() }
    var counted = DewSettle.MutationCount(atBegin: mutationsAtBegin)
    var finished = DewSettle.MutationCount(atBegin: resourcesAtBegin)
    var resources = 0
    while true {
      try Task.checkCancellation()
      let now = elapsed
      var sample = DewSettle.Sample(at: now, loading: browser.state.isLoading)
      if sampling {
        sample.unresponsive = true
      } else if let page = await sampleOnce() {
        func ago(_ key: String) -> TimeInterval? {
          guard let ms = (page[key] as? NSNumber)?.doubleValue, ms >= 0 else { return nil }
          return now - ms / 1000
        }
        let total = (page["total"] as? NSNumber)?.intValue ?? 0
        mutations = counted.count(total: total)
        resources = finished.count(total: (page["resources"] as? NSNumber)?.intValue ?? 0)
        sample.recentMutations = (page["recent"] as? NSNumber)?.intValue ?? 0
        sample.lastMutation = ago("mutation")
        sample.lastShift = ago("shift")
        sample.lastFrame = ago("frame")
        sample.hidden = page["hidden"] as? Bool ?? false
        if let resource = ago("resource"), resource > 0 { requests.activity(at: resource) }
      } else if sampling {
        sample.unresponsive = true
      } else {
        // Between documents: something is still happening.
        sample.lastMutation = now
      }
      sample.requests = Array(requests.running.values)
      sample.lastNetwork = requests.lastActivity
      let pending = DewSettle.pending(sample, rules: rules)
      if pending.isEmpty || Date() >= deadline {
        // Without `Network` events, the requests are those that finished while it watched (still running: not seen).
        return DewSettle.Report(settled: pending.isEmpty, waited: now, requests: events == nil ? resources : requests.seen, mutations: mutations, pending: pending,
                                longRequests: requests.longRunning(at: now, rules: rules), hidden: sample.hidden,
                                engine: browser.pageEngine, rules: rules)
      }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  /// One look at the page, given `sampleDeadline` to answer; nil when it didn't (`sampling` stays set until it does).
  private func sampleOnce() async -> [String: Any]? {
    sampling = true
    let commands = commands, look = look, window = rules.domWindow
    let answer = await commands.within(DewCommands.sampleDeadline) { [weak self] () -> [String: Any]? in
      defer { self?.sampling = false }
      return try await look(DewCommands.settleSampleScript(begin: false, window: window)) as? [String: Any]
    }
    return answer ?? nil
  }

  func cancel() { end() }

  private func end() {
    guard !ended else { return }
    ended = true
    let network = network
    events = nil
    let commands = commands, browser = browser, look = look
    if let network {
      Task { @MainActor in if await network.value { DevToolsDomains.release("Network", on: browser) } }
    }
    Task { @MainActor in
      _ = await commands.within(DewCommands.sampleDeadline) { try await look(DewCommands.settleEndScript) }
    }
  }
}
