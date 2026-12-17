import Foundation

/// The one script that carries out page tweaks, Dew's own and the same for every tweak: it
/// reads the plan (`PageTweakPlan`, data) and acts on the page's DOM from Dew's isolated world (`PageTweaks.world`), so
/// the page can't see it, call it or change what it does. It only sets inline style properties through the CSSOM
/// (`setProperty`, which takes a value or ignores it, so nothing in a value can reach past it), finds elements with
/// `querySelectorAll`, and adds one stylesheet of its own for `dark` and `font`. It never fetches, never reads what the
/// page shows to send it anywhere, and puts back every property it set when the plan changes or the tweak goes. It holds
/// the elements it changed weakly, so one the page removes is freed with it.
///
/// It runs when a document starts (and again whenever the tweaks change): what's already there is changed at once, and
/// what the page adds later is watched for, a scan at most every quarter second (a second on a page where a scan takes
/// over 30 ms; 2, 5, then 10 s after scans over 150 ms, and none after four of those in a row, which the report says for
/// the tweaks that were slow). Elements are found by role and name with `PageTweakNaming`, the function Hide This names
/// them with.
public enum PageTweakScript {
  /// `__dewTweaks.apply(plan)`, creating `__dewTweaks` in this world's document the first time.
  public static func apply(_ planJSON: String) -> String {
    "(\(source)).apply(\(planJSON)), true"
  }

  /// What each of this page's tweaks found: `{id: {found: n, targeted: bool, errors: n, slow: bool}}` (`found`: elements
  /// its targeted steps matched; a tweak with only page-wide steps isn't `targeted`; `slow`: scans were slow four times
  /// in a row, this tweak's part of them too, so the page isn't watched any more).
  public static let report = "self.__dewTweaks ? self.__dewTweaks.report() : {}"

  static let source = #"""
  self.__dewTweaks || (self.__dewTweaks = (() => {
    \#(PageTweakNaming.source)
    // What each element had before a tweak set it, kept weakly: an element the page removes (a feed's rows as it
    // scrolls) is let go with it, rather than held until the plan changes.
    let saved = new WeakMap(), touched = [], pruneAt = 500;
    let plan = [], sheet = null, observer = null, timer = null, wait = 250, found = {}, errors = {}, slowRuns = 0, gaveUp = false;
    const slowTweaks = new Set();
    const host = () => location.hostname.replace(/^www\./, '').toLowerCase();
    const here = () => plan.filter(t => host() === t.site || (!t.exact && host().endsWith('.' + t.site)));
    const find = target => {
      const out = new Set();
      if (target.role && target.name) {
        const want = tweakFlat(target.name);
        for (const el of document.querySelectorAll(tweakCandidates(target.role))) {
          if (tweakRoleOf(el) === target.role && tweakNameOf(el, target.role) === want) out.add(el);
        }
      }
      if (!out.size && target.selector) {
        const all = document.querySelectorAll(target.selector);
        // A fallback for a role and name finds one element or nothing: on a page where the named thing is missing, a
        // selector that matches several is matching something else. A target that's only a selector takes all.
        // One kept with its count (Hide This) finds at most that many, or it's finding something else.
        const most = target.role && target.name ? 1 : (target.count || Infinity);
        if (all.length <= most) all.forEach(el => out.add(el));
      }
      return [...out];
    };
    const set = (el, prop, value) => {
      let before = saved.get(el);
      if (!before) {
        saved.set(el, before = {});
        touched.push(new WeakRef(el));
        if (touched.length > pruneAt) { touched = touched.filter(r => r.deref()); pruneAt = Math.max(500, touched.length * 2); }
      }
      if (!(prop in before)) before[prop] = [el.style.getPropertyValue(prop), el.style.getPropertyPriority(prop)];
      if (el.style.getPropertyValue(prop) !== value || el.style.getPropertyPriority(prop) !== 'important') el.style.setProperty(prop, value, 'important');
    };
    const revert = () => {
      for (const ref of touched) {
        const el = ref.deref(), before = el && saved.get(el);
        if (!before) continue;
        for (const [prop, [value, priority]] of Object.entries(before)) {
          if (value) el.style.setProperty(prop, value, priority); else el.style.removeProperty(prop);
        }
      }
      saved = new WeakMap(); touched = []; pruneAt = 500;
      if (sheet) { sheet.remove(); sheet = null; }
    };
    const rule = (selector, props) => {
      if (!sheet || !sheet.isConnected) {
        sheet = document.createElement('style');
        sheet.setAttribute('data-dew-tweaks', '');
        (document.head || document.documentElement).appendChild(sheet);
      }
      const s = sheet.sheet;
      const r = s.cssRules[s.insertRule(selector + '{}', s.cssRules.length)];
      for (const [p, v] of Object.entries(props)) r.style.setProperty(p, v, 'important');
    };
    const scan = () => {
      timer = null;
      const started = performance.now();
      const wide = [];
      for (const t of here()) {
        const tweakStarted = performance.now();
        let n = 0, targeted = false;
        for (const step of t.steps) {
          try {
            if (step.op === 'hide' || step.op === 'style') {
              targeted = true;
              for (const el of find(step.target)) {
                n++;
                if (step.op === 'hide') set(el, 'display', 'none');
                else for (const [p, v] of Object.entries(step.set)) set(el, p, v);
              }
            } else if (step.op === 'zoom') {
              set(document.documentElement, 'zoom', String(step.level));
            } else {
              wide.push(step);
            }
          } catch (e) { errors[t.id] = (errors[t.id] || 0) + 1; }
        }
        if (performance.now() - tweakStarted > 100) slowTweaks.add(t.id);
        found[t.id] = { found: n, targeted, errors: errors[t.id] || 0, slow: gaveUp && slowTweaks.has(t.id) };
      }
      if (wide.length && (!sheet || !sheet.isConnected || sheet.sheet.cssRules.length === 0)) {
        for (const step of wide) {
          if (step.op === 'dark') {
            rule('html', { filter: 'invert(1) hue-rotate(180deg)', 'background-color': '#fff' });
            rule('img, video, picture, canvas, iframe, embed, object, svg image', { filter: 'invert(1) hue-rotate(180deg)' });
          } else if (step.op === 'font') {
            rule('body, body *:not(code):not(pre):not(kbd):not(samp):not(i):not([class*=icon]):not([class*=Icon])', { 'font-family': step.family });
          }
        }
      }
      // A slow scan (over 150 ms) waits longer before the next (2 s, 5 s, 10 s); after four in a row the page isn't
      // watched any more, and the tweaks that were slow themselves (or all, when none alone was) are reported slow.
      const took = performance.now() - started;
      if (took > 150) {
        slowRuns++;
        wait = [2000, 5000, 10000][Math.min(slowRuns - 1, 2)];
        if (slowRuns >= 4 && observer) {
          observer.disconnect();
          observer = null;
          gaveUp = true;
          const ids = slowTweaks.size ? [...slowTweaks] : Object.keys(found);
          for (const id of ids) if (found[id]) found[id].slow = true;
        }
      } else {
        slowRuns = 0;
        wait = took > 30 ? 1000 : 250;
      }
    };
    const later = () => { if (!timer) timer = setTimeout(scan, wait); };
    const watch = () => {
      if (observer || gaveUp) return;
      observer = new MutationObserver(later);
      observer.observe(document.documentElement || document, { childList: true, subtree: true });
    };
    return {
      apply(next) {
        revert();
        plan = Array.isArray(next) ? next : [];
        found = {}; errors = {}; slowRuns = 0; gaveUp = false; slowTweaks.clear();
        if (here().length) { scan(); watch(); } else if (observer) { observer.disconnect(); observer = null; }
        return true;
      },
      report() { if (timer) { clearTimeout(timer); scan(); } return found; },
    };
  })())
  """#
}
