import Foundation

/// Dew's one rule for what a person can see on a page, for everything that
/// hands page text to an agent: `dew text`, `dew text --markdown`, `dew html`, and `dew snapshot`. JavaScript that defines
/// one name, `dewVisibility`, for a walk from the top of the page down:
///
/// ```js
/// const V = dewVisibility();            // per read: caches styles and backgrounds
/// let s = V.element(el, up);            // up: the parent's answer (V.top for the root); s.why: '' or why it's hidden
/// const why = V.text(textNode, el, s);  // '' or why this run of text is hidden (el: the element holding it)
/// V.state(el)                            // element()'s answer for el, from the top of the page down to it
/// V.style(el)                            // its computed style, cached
/// V.masked(el)                           // its text is drawn masked (as dots): shown, but a secret
/// ```
///
/// `element` answers for the element and everything in it (`display-none`, `transparent`, `not-revealed`, `zero-size`,
/// `clipped`, `off-page`); once an element is hidden, what's in it is too. `text` answers for a run of text from where it
/// actually draws (`visibility-hidden`, `zero-size`, `tiny-text`, `clipped`, `off-page`, `transparent`, `low-contrast`).
/// Layout facts, not guesses about intent: a heading moved off the page for screen readers is left out as surely as an
/// injection is. Where Dew can't tell what's behind some text (an image, an overlay), it keeps it.
public enum DewPageVisibility {
  public static let script = #"""
    const dewVisibility = () => {
      const doc = document, root = doc.documentElement, body = doc.body;
      const sx = scrollX, sy = scrollY;
      const MIN_FONT = 6, MIN_CONTRAST = 1.1, MIN_ALPHA = 0.1;
      const styles = new Map(), backgrounds = new Map(), layers = new Map();
      const style = el => { let s = styles.get(el); if (!s) { s = getComputedStyle(el); styles.set(el, s); } return s; };
      // The page's whole scrollable area, in viewport coordinates: what's past it can't be scrolled to. Inside a box that
      // scrolls, that box's own area (`area` in an answer). Right to left, it scrolls leftward from the right edge.
      const pageWidth = Math.max(root.scrollWidth, innerWidth), pageHeight = Math.max(root.scrollHeight, innerHeight);
      const page = style(root).direction === 'rtl'
        ? { l: (root.clientWidth || innerWidth) - sx - pageWidth, r: (root.clientWidth || innerWidth) - sx, t: -sy, b: pageHeight - sy }
        : { l: -sx, r: pageWidth - sx, t: -sy, b: pageHeight - sy };
      // A page with no window yet can report a 0×0 viewport: then fixed boxes aren't held to it.
      const view = innerWidth > 0 && innerHeight > 0 ? { l: 0, t: 0, r: innerWidth, b: innerHeight } : null;
      const top = { why: '', clip: null, area: page };
      const outside = (r, c) => r.right <= c.l || r.bottom <= c.t || r.left >= c.r || r.top >= c.b;
      const parentOf = el => el.parentElement || (el.parentNode && el.parentNode.host) || null;
      const hides = v => v === 'hidden' || v === 'clip';
      const scrolls = v => v === 'auto' || v === 'scroll';
      const floats = s => s.position === 'absolute' || s.position === 'fixed';
      // clip: rect(0 0 0 0) and clip-path: inset(50%), the two ways screen-reader-only text is cut to nothing.
      const cutToNothing = s => {
        if (floats(s)) {
          const m = /^rect\(([^)]*)\)/.exec(s.clip);
          if (m) { const v = m[1].split(/[ ,]+/).map(parseFloat); if (v.length === 4 && (v[1] - v[3] <= 1 || v[2] - v[0] <= 1)) return true; }
        }
        const p = s.clipPath;
        return /^inset\(\s*(50|100)%/.test(p) || /^circle\(\s*0(px)?\s/.test(p + ' ') || /^polygon\(\s*0px 0px\s*\)/.test(p);
      };
      const filteredOut = s => {
        const m = /opacity\(\s*([\d.]+)(%?)\s*\)/.exec(s.filter || '');
        return !!m && parseFloat(m[1]) / (m[2] ? 100 : 1) < 0.05;
      };
      // Transparent but set to fade in (a transition on opacity, or an animation): content revealed on scroll, which a
      // page read in the background may never show. Left out like the rest, under its own name.
      const fadesIn = s => {
        if (s.animationName && s.animationName !== 'none') return true;
        const props = s.transitionProperty.split(',').map(p => p.trim()), times = s.transitionDuration.split(',').map(parseFloat);
        return props.some((p, i) => (p === 'opacity' || p === 'all') && times[i % times.length] > 0);
      };
      const hidden = (why, up) => ({ why, clip: up.clip, area: up.area });

      const element = (el, up = top) => {
        if (up.why) return up;
        const s = style(el);
        if (s.display === 'none' || s.contentVisibility === 'hidden') return hidden('display-none', up);
        if (parseFloat(s.opacity) < 0.05) return hidden(fadesIn(s) ? 'not-revealed' : 'transparent', up);
        if (filteredOut(s)) return hidden('transparent', up);
        if (s.display === 'contents') return up;
        if (el === root || el === body) return up;
        const r = el.getBoundingClientRect();
        const clips = s.overflowX !== 'visible' || s.overflowY !== 'visible';
        if (clips && (r.width <= 1 || r.height <= 1)) return hidden('zero-size', up);
        if ((el.tagName === 'IMG' || el.tagName === 'svg') && (r.width <= 1 || r.height <= 1)) return hidden('zero-size', up);
        if (cutToNothing(s)) return hidden('clipped', up);
        const positioned = floats(s);
        // A fixed box never scrolls: past the window, it can't be seen.
        const area = s.position === 'fixed' ? view : up.area;
        if (r.width > 0 && r.height > 0) {
          if (area && outside(r, area)) return hidden('off-page', up);
          // Something positioned can draw outside a box that clips (it clips only what it contains as a containing block),
          // so only what's in the normal flow is held to it.
          if (up.clip && !positioned && outside(r, up.clip)) return hidden('clipped', up);
        }
        // What a box that scrolls holds can be scrolled to, so only that box's own clipping applies inside it.
        const scroller = scrolls(s.overflowX) || scrolls(s.overflowY);
        let clip = positioned || scroller ? null : up.clip;
        if (hides(s.overflowX) || hides(s.overflowY)) {
          const c = clip || { l: -Infinity, t: -Infinity, r: Infinity, b: Infinity };
          clip = { l: hides(s.overflowX) ? Math.max(c.l, r.left) : c.l, r: hides(s.overflowX) ? Math.min(c.r, r.right) : c.r,
                   t: hides(s.overflowY) ? Math.max(c.t, r.top) : c.t, b: hides(s.overflowY) ? Math.min(c.b, r.bottom) : c.b };
        }
        let inner = area;
        if (scroller) {
          const width = Math.max(el.scrollWidth, el.clientWidth), height = Math.max(el.scrollHeight, el.clientHeight);
          const t = r.top + el.clientTop - el.scrollTop;
          // Right to left, scrollLeft runs from 0 down: the content's right edge is the box's, plus how far it has scrolled.
          const right = r.left + el.clientLeft + el.clientWidth - el.scrollLeft;
          const l = s.direction === 'rtl' ? right - width : r.left + el.clientLeft - el.scrollLeft;
          inner = { l, t, r: l + width, b: t + height };
        }
        return { why: '', clip, area: inner };
      };
      const state = el => {
        const chain = [];
        for (let p = el; p; p = parentOf(p)) chain.unshift(p);
        let s = top;
        for (const p of chain) s = element(p, s);
        return s;
      };

      const rgba = c => {
        const m = /^rgba?\(([^)]*)\)$/.exec(c || '');
        if (!m) return null;
        const p = m[1].split(/[\s,\/]+/).filter(Boolean).map(parseFloat);
        return p.length < 3 || p.some(isNaN) ? null : [p[0], p[1], p[2], p.length > 3 ? p[3] : 1];
      };
      const over = (c, under) => [0, 1, 2].map(i => c[i] * c[3] + under[i] * (1 - c[3])).concat(1);
      const painted = s => { const c = rgba(s.backgroundColor); return s.backgroundImage !== 'none' || (!!c && c[3] > 0.05); };
      // The window's own color: dark when the page asks for it (CSS or <meta name=color-scheme>; the meta tag doesn't show
      // in the root's computed style) and, for "light dark", when the Mac is dark.
      const canvas = () => {
        let scheme = style(root).colorScheme || 'normal';
        if (scheme === 'normal') { const meta = doc.querySelector('meta[name="color-scheme" i]'); if (meta) scheme = meta.content || 'normal'; }
        const dark = /dark/.test(scheme) && (!/light/.test(scheme) || matchMedia('(prefers-color-scheme: dark)').matches);
        return dark ? [18, 18, 18, 1] : [255, 255, 255, 1];
      };
      // The color behind el's text, as its ancestors paint it, and the element that paints it ({c, from}); null under an
      // image or gradient.
      const background = el => {
        if (backgrounds.has(el)) return backgrounds.get(el);
        const s = style(el);
        let out = null;
        if (s.backgroundImage === 'none') {
          const c = rgba(s.backgroundColor);
          if (c && c[3] >= 0.99) out = { c, from: el };
          else if (c) {
            const parent = parentOf(el);
            const under = parent ? background(parent) : { c: canvas(), from: null };
            out = under && (c[3] > 0 ? { c: over(c, under.c), from: under.from } : under);
          }
        }
        backgrounds.set(el, out);
        return out;
      };
      // What else could be under some text than its ancestors' color, decided by where boxes are and what color they
      // paint, not by whether something is near: an image, video or background image under at least half of the text is a
      // backdrop Dew can't see into; a box or ::before of a solid color there is another color the text may be read on.
      // The same answer whether the text is on screen or not.
      const MEDIA = new Set(['IMG', 'VIDEO', 'CANVAS', 'PICTURE', 'svg', 'IFRAME', 'OBJECT', 'EMBED']);
      const COVER = 0.5, ROW = 256, MAX_ROWS = 64;
      // Whether a transform turns a box (rotation, skew, perspective, or a 3D turn). Moving and scaling don't: then
      // getBoundingClientRect is the box that's painted.
      const turns = t => {
        if (!t || t === 'none') return false;
        const m = /^matrix(3d)?\(([^)]*)\)$/.exec(t);
        if (!m) return true;
        const v = m[2].split(',').map(parseFloat);
        if (!m[1]) return v[1] !== 0 || v[2] !== 0;
        return v[1] !== 0 || v[4] !== 0 || v[2] !== 0 || v[6] !== 0 || v[8] !== 0 || v[9] !== 0 || v[3] !== 0 || v[7] !== 0 || v[11] !== 0;
      };
      // A box that paints a shape inside its outer box (a clip-path, a mask, turned): where it paints can't be told from
      // its box, so over text it means Dew can't tell what's behind, and the text stays.
      const shaped = s => s.clipPath !== 'none' || (s.maskImage || 'none') !== 'none' || (s.webkitMaskImage || 'none') !== 'none'
        || turns(s.transform) || (s.rotate || 'none') !== 'none';
      // Painted after in-flow backgrounds, whatever comes first in the page (CSS stacking, with z-index auto).
      const lifted = s => s.position !== 'static';
      const overlap = (a, b) => Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left))
        * Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
      // Every box in the page that paints (media, a background image, a background color), by 256 px rows of the page;
      // made the first time some text looks the same color as its background, so ordinary pages never pay for it.
      let painters = null;
      const rowsOf = b => [Math.floor((b.top + sy) / ROW), Math.floor((b.bottom + sy) / ROW)];
      const paintersUnder = box => {
        if (!painters) {
          painters = { rows: new Map(), tall: [] };
          for (const e of doc.querySelectorAll('body *')) {
            if (e.ownerSVGElement) continue;
            const es = style(e);
            if (es.display === 'none') continue;
            const media = MEDIA.has(e.tagName), image = es.backgroundImage !== 'none', c = rgba(es.backgroundColor);
            if (!media && !image && !(c && c[3] > 0.05)) continue;
            const b = e.getBoundingClientRect();
            if (b.width <= 0 || b.height <= 0) continue;
            const item = { e, b, unknown: media || image || shaped(es), c };
            const [first, last] = rowsOf(b);
            if (last - first > MAX_ROWS) { painters.tall.push(item); continue; }
            for (let i = first; i <= last; i++) { if (!painters.rows.has(i)) painters.rows.set(i, []); painters.rows.get(i).push(item); }
          }
        }
        const out = new Set(painters.tall), [first, last] = rowsOf(box);
        for (let i = first; i <= last; i++) for (const item of painters.rows.get(i) || []) out.add(item);
        return out;
      };
      // A painted ::before / ::after of el, with the box it most likely has: its own size when it has one, else (when it's
      // positioned, an overlay) its element's box.
      const pseudos = el => {
        if (layers.has(el)) return layers.get(el);
        const out = [];
        for (const which of ['::before', '::after']) {
          const ps = getComputedStyle(el, which);
          if (ps.content === 'none' || ps.content === 'normal' || !painted(ps)) continue;
          const r = el.getBoundingClientRect(), w = parseFloat(ps.width), h = parseFloat(ps.height);
          let b = null;
          if (w > 0 && h > 0) b = { left: r.left, top: r.top, right: r.left + w, bottom: r.top + h };
          else if (floats(ps)) b = r;
          if (b) out.push({ b, unknown: ps.backgroundImage !== 'none' || shaped(ps), c: rgba(ps.backgroundColor) });
        }
        layers.set(el, out);
        return out;
      };
      // Whether the text may be read on something under it rather than on its ancestors' color (`behind`).
      const readableOnSomething = (box, el, fill, behind) => {
        const area = (box.right - box.left) * (box.bottom - box.top);
        const saves = item => overlap(box, item.b) >= area * COVER
          && (item.unknown || (!!item.c && shows(fill, item.c[3] >= 0.99 ? item.c : over(item.c, behind.c))));
        for (let p = el; p; p = parentOf(p)) {
          if (pseudos(p).some(saves)) return true;
          if (p === behind.from) break;
        }
        const from = behind.from;
        for (const item of paintersUnder(box)) {
          const e = item.e;
          // Its ancestors' colors are `behind` already.
          if (e.contains(el)) continue;
          // A box that comes before the one painting the background, and isn't inside it, is under that background, unless
          // it's positioned and that box isn't: then it paints over that background, wherever it is in the page.
          if (from && !from.contains(e) && !(from.compareDocumentPosition(e) & Node.DOCUMENT_POSITION_FOLLOWING)
              && (!lifted(style(e)) || lifted(style(from)))) continue;
          if (!saves(item)) continue;
          if (e.checkVisibility && !e.checkVisibility({ opacityProperty: true, visibilityProperty: true })) continue;
          // Measured as its ancestors clip it: a dark box inside a 4 px strip covers 4 px.
          const up = state(parentOf(e) || e);
          if (element(e, up).why) continue;
          const clip = style(e).position === 'fixed' ? null : up.clip;
          if (clip && !saves({ ...item, b: { left: Math.max(item.b.left, clip.l), top: Math.max(item.b.top, clip.t),
                                            right: Math.min(item.b.right, clip.r), bottom: Math.min(item.b.bottom, clip.b) } })) continue;
          return true;
        }
        return false;
      };
      const luminance = c => {
        const [r, g, b] = c.slice(0, 3).map(v => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); });
        return 0.2126 * r + 0.7152 * g + 0.0722 * b;
      };
      const contrast = (a, b) => { const x = luminance(a), y = luminance(b); return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05); };
      const shows = (fill, behind) => fill[3] >= MIN_ALPHA && (!behind || contrast(over(fill, behind), behind) >= MIN_CONTRAST);
      // A text shadow draws the text too: in its own color, so it counts when that color shows.
      const shadowShows = (s, behind) => s.textShadow !== 'none'
        && (s.textShadow.match(/rgba?\([^)]*\)/g) || []).some(c => { const f = rgba(c); return f && shows(f, behind); });

      const range = doc.createRange();
      const text = (node, el, state) => {
        if (state.why) return state.why;
        const s = style(el);
        if (s.visibility !== 'visible') return 'visibility-hidden';
        if (el.tagName === 'OPTION' || el.tagName === 'OPTGROUP') return '';
        range.selectNodeContents(node);
        let l = Infinity, t = Infinity, r = -Infinity, b = -Infinity;
        for (const q of range.getClientRects()) {
          if (q.width <= 0 || q.height <= 0) continue;
          l = Math.min(l, q.left); t = Math.min(t, q.top); r = Math.max(r, q.right); b = Math.max(b, q.bottom);
        }
        if (l === Infinity || r - l <= 1 || b - t <= 1) return 'zero-size';
        if (parseFloat(s.fontSize) < MIN_FONT || b - t < 4) return 'tiny-text';
        const box = { left: l, top: t, right: r, bottom: b };
        if (state.area && outside(box, state.area)) return 'off-page';
        if (state.clip && outside(box, state.clip)) return 'clipped';
        // Color. Text clipped to its background (gradient text) draws with that background where its own color is
        // see-through; an image there can't be judged.
        const clipped = s.backgroundClip === 'text' || s.webkitBackgroundClip === 'text';
        if (clipped && s.backgroundImage !== 'none') return '';
        let fill = rgba(s.webkitTextFillColor) || rgba(s.color);
        if (!fill) return '';
        if (clipped && fill[3] < MIN_ALPHA) fill = rgba(s.backgroundColor) || fill;
        const behind = background(clipped ? parentOf(el) || el : el);
        if (shows(fill, behind && behind.c)) return '';
        if (shadowShows(s, behind && behind.c)) return '';
        if (fill[3] < MIN_ALPHA) return 'transparent';
        // The color behind looks the same as the text's: hidden, unless it's read on something else under it.
        if (!behind || readableOnSomething(box, el, fill, behind)) return '';
        return 'low-contrast';
      };
      // Drawn masked, as dots (-webkit-text-security, inherited): shown, but what it says is a secret.
      const masked = el => { const s = style(el), v = s.webkitTextSecurity || s.getPropertyValue('-webkit-text-security') || ''; return v !== '' && v !== 'none'; };
      return { element, text, state, style, top, masked };
    };
    """#
}
