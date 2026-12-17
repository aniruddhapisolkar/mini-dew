import Foundation

/// The page script behind `dew text`, `dew text --markdown` and `dew html` (`DewCommands`), applying `DewPageVisibility`:
/// one walk over the page that renders plain text, markdown or HTML. Foundation only, so the iOS app reads a page for its
/// chat the way the Mac does.
public enum DewPageRead {
  /// `dew text --markdown` as a script that returns the page's main content as one string ("" when there's none): what
  /// Dew Agent's one-step jobs read of a page (Explain, Magic Previews), and the iOS app's chat.
  public static let markdownTextScript = """
    (() => { const r = \(script)({format: 'markdown', all: false, full: false, selector: null}); \
    return r && typeof r.text === 'string' ? r.text : '' })()
    """

  /// Reads the page (or `selector`'s element) as `format`, leaving out what `DewPageVisibility` calls hidden unless `all`.
  /// `{text, title, from, hidden: {blocks, bytes, reasons, reasonBytes}, clutter?}` or `{error}`.
  public static let script = #"""
    ((o) => {
      \#(DewPageVisibility.script)
      const V = dewVisibility(), md = o.format === 'markdown', html = o.format === 'html';
      const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK', 'TITLE', 'BASE']);
      // innerText has a button's label, so it stays; a field's value, a list's options and media aren't page text.
      const NOT_TEXT = new Set(['INPUT', 'TEXTAREA', 'SELECT', 'IFRAME', 'FRAME', 'OBJECT', 'EMBED', 'CANVAS', 'VIDEO', 'AUDIO', 'svg', 'MATH']);
      const BLOCK_TAGS = new Set(['ADDRESS', 'ARTICLE', 'ASIDE', 'BLOCKQUOTE', 'DD', 'DETAILS', 'DIALOG', 'DIV', 'DL', 'DT', 'FIELDSET',
        'FIGCAPTION', 'FIGURE', 'FOOTER', 'FORM', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'HEADER', 'HR', 'LI', 'MAIN', 'NAV', 'OL',
        'P', 'PRE', 'SECTION', 'SUMMARY', 'TABLE', 'TBODY', 'THEAD', 'TFOOT', 'TR', 'TD', 'TH', 'UL', 'MENU', 'CAPTION', 'BODY', 'HTML']);

      // What was left out (or kept, with all): blocks, bytes, and why.
      const counted = new Set(), seen = new Set(), reasons = {}, reasonBytes = {};
      let blocks = 0, bytes = 0;
      const enc = new TextEncoder();
      const flat = s => (s || '').replace(/\s+/g, ' ').trim();
      const note = (why, key, node, text) => {
        const t = flat(text);
        if (!t || seen.has(node)) return;
        seen.add(node);
        const size = enc.encode(t).length;
        bytes += size;
        reasonBytes[why] = (reasonBytes[why] || 0) + size;
        if (counted.has(key)) return;
        counted.add(key); blocks++;
        reasons[why] = (reasons[why] || 0) + 1;
      };
      const report = () => ({ blocks, bytes, reasons, reasonBytes });
      const hiddenNodes = new Set();
      const check = (el, up) => {
        const s = V.element(el, up);
        if (s.why && !up.why) { note(s.why, el, el, el.textContent); hiddenNodes.add(el); }
        return s;
      };
      const checkText = (node, el, up) => {
        if (up.why) return up.why;
        const why = V.text(node, el, up);
        if (why) { note(why, el, node, node.data); hiddenNodes.add(node); }
        return why;
      };
      const kids = node => {
        if (node.shadowRoot) return node.shadowRoot.childNodes;
        if (node.tagName === 'SLOT') { const a = node.assignedNodes({ flatten: true }); if (a.length) return a; }
        return node.childNodes;
      };
      const stateOf = V.state;

      let target = o.selector ? document.querySelector(o.selector) : null;
      if (o.selector && !target) return { error: 'selector' };

      // HTML: the element's (or the document's) HTML with hidden text, and comments, taken out. Only text hidden by a trick
      // goes: agents read HTML to find what to click, so hidden inputs, closed menus (display:none, visibility:hidden),
      // content waiting to fade in and empty hidden controls stay.
      if (html) {
        const KEEP = new Set(['display-none', 'visibility-hidden', 'not-revealed']);
        const el = target || document.documentElement;
        const walkRoot = target || document.body || el;
        const comments = [], maskedNodes = new Set();
        const visit = (node, up) => {
          for (const k of kids(node)) {
            if (k.nodeType === 8) { comments.push(k); continue; }
            if (k.nodeType === 3) {
              if (!k.parentElement || /^\s*$/.test(k.data)) continue;
              if (V.masked(k.parentElement)) maskedNodes.add(k);
              const why = V.text(k, k.parentElement, up);
              if (why && !KEEP.has(why)) { note(why, k.parentElement, k, k.data); hiddenNodes.add(k); }
              continue;
            }
            if (k.nodeType !== 1 || SKIP.has(k.tagName)) continue;
            const s = V.element(k, up);
            if (!s.why) { visit(k, s); continue; }
            if (!KEEP.has(s.why) && flat(k.textContent)) { note(s.why, k, k, k.textContent); hiddenNodes.add(k); }
          }
        };
        const start = target ? stateOf(target) : V.top;
        if (start.why && !KEEP.has(start.why) && flat(el.textContent)) { note(start.why, el, el, el.textContent); hiddenNodes.add(el); }
        else if (!start.why) visit(walkRoot, start);
        if (o.all) return { text: el.outerHTML, title: document.title, from: 'page', hidden: report() };
        if (hiddenNodes.has(el)) return { text: '', title: document.title, from: 'page', hidden: report() };
        for (const c of comments) hiddenNodes.add(c);
        const copy = el.cloneNode(true);
        const prune = (a, b) => {
          const ak = a.childNodes, bk = [...b.childNodes];
          for (let i = 0; i < ak.length && i < bk.length; i++) {
            if (hiddenNodes.has(ak[i])) bk[i].remove();
            else if (maskedNodes.has(ak[i])) bk[i].data = '••••';
            else if (ak[i].nodeType === 1) prune(ak[i], bk[i]);
          }
        };
        prune(el, copy);
        return { text: copy.outerHTML, title: document.title, from: 'page', hidden: report() };
      }

      // Main content (markdown without --full): main, one article, or the block whose paragraphs score best.
      const CLUTTER = /(^|[\s_-])(ads?|advert\w*|sponsor\w*|promo\w*|banners?|cookies?|consent|gdpr|newsletter|subscribe|signup|share|sharing|social|related|recommend\w*|comments?|breadcrumbs?|sidebar|skip-?link|popup|modal|outbrain|taboola|disqus|footer|masthead|navbar|menu)([\s_-]|$)/i;
      const GOOD = /(^|[\s_-])(article|body|content|entry|main|post|story|text|blog|prose|markdown)([\s_-]|$)/i;
      const SKIP_ROLES = new Set(['navigation', 'banner', 'contentinfo', 'complementary', 'search', 'menu', 'menubar', 'toolbar', 'dialog', 'alertdialog', 'tablist']);
      const label = el => (typeof el.className === 'string' ? el.className : '') + ' ' + (el.id || '');
      // textContent, not innerText: these run for many elements, and innerText lays each one out.
      const textLength = el => flat(el.textContent).length;
      const linkDensity = el => {
        const total = textLength(el) || 1;
        let links = 0;
        for (const a of el.querySelectorAll('a')) links += flat(a.textContent).length;
        return links / total;
      };
      let from = 'page';
      const pickMain = () => {
        const body = document.body;
        if (!body) return null;
        const shows = el => !stateOf(el).why;
        const mains = [...document.querySelectorAll('main, [role=main]')].filter(shows);
        if (mains.length === 1 && textLength(mains[0]) > 200) { from = 'main'; return mains[0]; }
        const articles = [...document.querySelectorAll('article')].filter(shows).map(a => [a, textLength(a)]).sort((a, b) => b[1] - a[1]);
        const all = articles.reduce((n, a) => n + a[1], 0);
        if (articles.length && articles[0][1] > 200 && articles[0][1] >= all * 0.6) { from = 'article'; return articles[0][0]; }
        if (mains.length === 1) { from = 'main'; return mains[0]; }
        const scores = new Map();
        const base = el => (GOOD.test(label(el)) ? 25 : 0) - (CLUTTER.test(label(el)) ? 25 : 0)
          + ({ DIV: 5, ARTICLE: 10, SECTION: 3, PRE: 3, TD: 3, BLOCKQUOTE: 3, FORM: -3, UL: -3, OL: -3, DL: -3, TH: -5 }[el.tagName] || 0);
        for (const p of body.querySelectorAll('p, pre, td, blockquote')) {
          const t = flat(p.textContent);
          if (t.length < 25) continue;
          const points = 1 + t.split(',').length - 1 + Math.min(3, Math.floor(t.length / 100));
          let a = p.parentElement;
          for (let level = 0; a && a !== document.documentElement && level < 3; level++, a = a.parentElement) {
            if (!scores.has(a)) scores.set(a, base(a));
            scores.set(a, scores.get(a) + points / (level === 0 ? 1 : level * 2));
          }
        }
        let best = null, bestScore = 0;
        for (const [el, score] of scores) {
          const s = score * (1 - linkDensity(el));
          if (s > bestScore) { best = el; bestScore = s; }
        }
        if (best && bestScore >= 20 && best !== body) { from = 'scored'; return best; }
        return null;
      };
      let root, mainOnly = false;
      if (target) { root = target; from = 'selector'; }
      else if (md && !o.full) { root = pickMain(); mainOnly = true; if (!root) { root = document.body; from = 'body'; } }
      else root = document.body || document.documentElement;
      if (!root) return { text: '', title: document.title, from, hidden: report() };
      const rootLength = mainOnly ? Math.max(1, textLength(root)) : 1;
      let clutterBlocks = 0, clutterChars = 0;
      // Inside the main content, what isn't the content: navigation, asides, footers, forms, ads and link lists.
      const clutter = el => {
        if (!mainOnly) return false;
        const tag = el.tagName, role = (el.getAttribute('role') || '').trim();
        if (tag === 'BODY' || tag === 'MAIN' || tag === 'ARTICLE') return false;
        const kind = tag === 'NAV' || tag === 'ASIDE' || tag === 'FOOTER' || tag === 'FORM' || tag === 'DIALOG' || SKIP_ROLES.has(role)
          || (tag === 'HEADER' && !el.closest('article, main, [role=main]'));
        const named = !kind && CLUTTER.test(label(el));
        const links = !kind && !named && (tag === 'UL' || tag === 'OL' || tag === 'DIV' || tag === 'SECTION') && el.getElementsByTagName('a').length >= 3;
        if (!kind && !named && !links) return false;
        // Never most of the content: a wrapper called "has-sidebar" holds the article, and a whole page can sit in a
        // <form> (ASP.NET).
        if (textLength(el) > rootLength * 0.3) return false;
        return kind || named || linkDensity(el) > 0.8;
      };

      // Rendering. Blocks are {s, gap}: the text and how many line breaks go before and after it.
      const join = list => {
        let out = '', gap = 0;
        for (const b of list) {
          if (!b.s) continue;
          out += out ? '\n'.repeat(Math.max(gap, b.gap)) : '';
          out += b.s;
          gap = b.gap;
        }
        return out;
      };
      const escapeInline = s => md ? s.replace(/([\\`*\[\]])/g, '\\$1').replace(/(^|\W)_|_(?=\W|$)/g, m => m.replace('_', '\\_')).replace(/</g, '&lt;') : s;
      // A <br> in markdown is a hard break, a backslash at the end of the line; BREAK marks one until the line is final.
      const BREAK = '\u0001';
      const finish = s => {
        let lines = s.replace(/[ \t\u00a0]+/g, m => m.includes('\u00a0') ? m : ' ').split('\n').map(l => l.trim());
        if (md) lines = lines.map(l => l.replace(/^([#>+-])(\s|$)/, '\\$1$2').replace(/^(\d+)([.)])(\s|$)/, '$1\\$2$3'));
        const out = lines.join('\n').replace(/\n{3,}/g, '\n\n').trim();
        return out.replace(/^\u0001+$/gm, '').replace(/\u0001+(?=\n)/g, '\\').replace(/\u0001/g, '').replace(/\n{3,}/g, '\n\n').trim();
      };
      const unbreak = s => s.replace(/\u0001/g, '');
      const fence = (code, lang) => {
        const runs = code.match(/`+/g) || [];
        const ticks = '`'.repeat(Math.max(3, ...runs.map(r => r.length + 1)));
        return ticks + (lang || '') + '\n' + code.replace(/\n+$/, '') + '\n' + ticks;
      };
      const wrapInline = (raw, before, after) => {
        const m = /^(\s*)([\s\S]*?)(\s*)$/.exec(raw);
        return m[2] ? m[1] + before + m[2] + after + m[3] : raw;
      };
      const url = u => u.replace(/ /g, '%20').replace(/\(/g, '%28').replace(/\)/g, '%29');
      const isBlock = (el, s) => {
        const d = s.display;
        if (d === 'none') return BLOCK_TAGS.has(el.tagName);
        return !(d.startsWith('inline') || d === 'contents' || d.startsWith('ruby') || d === 'table-cell' && el.tagName !== 'TD' && el.tagName !== 'TH');
      };

      // Visits node's children, handing inline text to inline(s) and rendered blocks to block(list).
      const collect = (node, up, pre, inline, block) => {
        for (const k of kids(node)) {
          if (k.nodeType === 3) {
            if (!pre && /^\s*$/.test(k.data)) { inline(' '); continue; }
            const el = k.parentElement || node;
            if (checkText(k, el, up) && !o.all) continue;
            // Drawn as dots: what it says stays in the page, with --all too.
            if (V.masked(el)) { inline(' •••• '); continue; }
            const ws = V.style(el).whiteSpace || '';
            let t = k.data;
            if (pre) { inline(t); continue; }
            if (ws.startsWith('pre') || ws === 'break-spaces') t = ws === 'pre-line' ? t.replace(/[ \t]+/g, ' ') : t;
            else t = t.replace(/[ \t\n\r\f]+/g, ' ');
            inline(escapeInline(t));
            continue;
          }
          if (k.nodeType !== 1 || SKIP.has(k.tagName)) continue;
          const s = check(k, up);
          if (s.why && !o.all) continue;
          if (NOT_TEXT.has(k.tagName)) continue;
          if (clutter(k)) { clutterBlocks++; clutterChars += textLength(k); continue; }
          const style = V.style(k);
          if (style.display === 'contents' && !pre) { collect(k, s, pre, inline, block); continue; }
          if (!pre && isBlock(k, style)) block(renderBlock(k, s));
          else inline(renderInline(k, s, pre));
        }
      };
      const blocksOf = (el, up) => {
        const out = [];
        let run = '';
        const flush = () => { const t = finish(run); run = ''; if (t) out.push({ s: t, gap: md ? 2 : 1 }); };
        collect(el, up, false, t => { run += t; }, list => { flush(); out.push(...list); });
        flush();
        return out;
      };
      const inlineOf = (el, up, pre) => {
        let out = '';
        collect(el, up, pre, t => { out += t; }, list => { out += ' ' + join(list).replace(/\n+/g, ' ') + ' '; });
        return out;
      };
      const textOf = (el, up) => finish(unbreak(inlineOf(el, up, false))).replace(/\n+/g, ' ');

      const renderInline = (el, up, pre) => {
        const tag = el.tagName;
        if (tag === 'BR') return pre || !md ? '\n' : BREAK + '\n';
        if (pre) return inlineOf(el, up, true);
        if (tag === 'IMG') {
          if (!md) return '';
          const alt = flat(el.getAttribute('alt')).replace(/[\[\]]/g, '');
          const src = el.currentSrc || el.src || '';
          if (/^https?:/.test(src)) return `![${alt}](${url(src)})`;
          return alt ? `![${alt}]` : '';
        }
        const raw = inlineOf(el, up, false);
        if (!md) return raw;
        if (tag === 'A') {
          const href = el.href || '';
          if (!href || /^(javascript|data):/i.test(href) || !raw.trim()) return raw;
          return wrapInline(unbreak(raw).replace(/\n+/g, ' '), '[', `](${url(href)})`);
        }
        if (tag === 'STRONG' || tag === 'B') return wrapInline(raw, '**', '**');
        if (tag === 'EM' || tag === 'I' || tag === 'CITE') return wrapInline(raw, '*', '*');
        if (tag === 'DEL' || tag === 'S') return wrapInline(raw, '~~', '~~');
        if (tag === 'CODE' || tag === 'KBD' || tag === 'SAMP') {
          const code = inlineOf(el, up, true).replace(/\s+/g, ' ');
          if (!code.trim()) return code;
          const runs = code.match(/`+/g) || [];
          const ticks = '`'.repeat(Math.max(1, ...runs.map(r => r.length + 1)));
          const pad = code.startsWith('`') || code.endsWith('`') ? ' ' : '';
          return ticks + pad + code + pad + ticks;
        }
        return raw;
      };

      const listItems = (list, up) => {
        const ordered = list.tagName === 'OL';
        let n = ordered ? (parseInt(list.getAttribute('start'), 10) || 1) : 0;
        const items = [];
        for (const k of kids(list)) {
          if (k.nodeType !== 1 || SKIP.has(k.tagName)) continue;
          const s = check(k, up);
          if (s.why && !o.all) continue;
          if (clutter(k)) { clutterBlocks++; clutterChars += textLength(k); continue; }
          const body = k.tagName === 'LI' ? join(blocksOf(k, s).map(b => ({ s: b.s, gap: 1 }))) : join(renderBlock(k, s));
          if (!body) continue;
          if (!md) { items.push(body); continue; }
          const marker = k.tagName !== 'LI' ? '' : ordered ? `${n++}. ` : '- ';
          const indent = ' '.repeat(marker.length);
          items.push(marker + body.split('\n').map((l, i) => i === 0 || !l ? l : indent + l).join('\n'));
        }
        return items.join('\n');
      };

      const tableOf = (table, up) => {
        const rows = [];
        let layout = !!table.querySelector('table');
        const visitRows = (node, s0) => {
          for (const k of kids(node)) {
            if (k.nodeType !== 1 || SKIP.has(k.tagName)) continue;
            const s = check(k, s0);
            if (s.why && !o.all) continue;
            if (k.tagName === 'TR') rows.push([k, s]);
            else if (k.tagName === 'THEAD' || k.tagName === 'TBODY' || k.tagName === 'TFOOT') visitRows(k, s);
          }
        };
        visitRows(table, up);
        const grid = [];
        let header = false, width = 0;
        rows.forEach(([tr, s], i) => {
          const cells = [];
          for (const c of kids(tr)) {
            if (c.nodeType !== 1 || (c.tagName !== 'TD' && c.tagName !== 'TH')) continue;
            const cs = check(c, s);
            if (cs.why && !o.all) { cells.push(''); continue; }
            const t = md ? textOf(c, cs).replace(/\|/g, '\\|') : textOf(c, cs);
            cells.push(t);
            for (let span = (parseInt(c.getAttribute('colspan'), 10) || 1) - 1; span > 0 && span < 50; span--) cells.push('');
            if (i === 0 && (c.tagName === 'TH' || tr.parentElement && tr.parentElement.tagName === 'THEAD')) header = true;
          }
          width = Math.max(width, cells.length);
          if (cells.some(Boolean)) grid.push(cells);
        });
        if (!grid.length) return [];
        if (!md) return [{ s: grid.map(r => r.join('\t')).join('\n'), gap: 1 }];
        if (layout || width < 2 && !header) return blocksOf(table, up);
        const caption = table.querySelector('caption');
        const out = [];
        if (caption) { const t = textOf(caption, check(caption, up)); if (t) out.push({ s: `*${t}*`, gap: 2 }); }
        const line = r => '| ' + Array.from({ length: width }, (_, i) => r[i] || '').join(' | ') + ' |';
        const lines = header ? [line(grid[0])] : [line(Array(width).fill(''))];
        lines.push('| ' + Array(width).fill('---').join(' | ') + ' |');
        for (const r of header ? grid.slice(1) : grid) lines.push(line(r));
        out.push({ s: lines.join('\n'), gap: 2 });
        return out;
      };

      const renderBlock = (el, up) => {
        const tag = el.tagName, role = el.getAttribute('role');
        const level = /^H[1-6]$/.test(tag) ? +tag[1] : role === 'heading' ? (+el.getAttribute('aria-level') || 2) : 0;
        if (level) {
          const t = textOf(el, up);
          return t ? [{ s: md ? '#'.repeat(level) + ' ' + t : t, gap: 2 }] : [];
        }
        if (tag === 'PRE') {
          const code = inlineOf(el, up, true);
          if (!code.trim()) return [];
          if (!md) return [{ s: code.replace(/\n+$/, ''), gap: 2 }];
          const holder = el.querySelector('code') || el;
          const lang = ((holder.className || '') + ' ' + (el.className || '')).match(/(?:^|\s)(?:language|lang|highlight-source)-([\w+#.-]+)/);
          return [{ s: fence(code, lang ? lang[1] : ''), gap: 2 }];
        }
        if (tag === 'UL' || tag === 'OL' || tag === 'MENU') {
          const t = listItems(el, up);
          return t ? [{ s: t, gap: md ? 2 : 1 }] : [];
        }
        if (tag === 'TABLE') return tableOf(el, up);
        if (tag === 'HR') return md ? [{ s: '---', gap: 2 }] : [];
        if (tag === 'BLOCKQUOTE') {
          const t = join(blocksOf(el, up));
          if (!t) return [];
          return [{ s: md ? t.split('\n').map(l => l ? '> ' + l : '>').join('\n') : t, gap: 2 }];
        }
        if (tag === 'P') {
          const t = join(blocksOf(el, up));
          return t ? [{ s: t, gap: 2 }] : [];
        }
        if (tag === 'DT' && md) {
          const t = textOf(el, up);
          return t ? [{ s: `**${t}**`, gap: 1 }] : [];
        }
        if (tag === 'DD' && md) {
          const t = join(blocksOf(el, up));
          return t ? [{ s: ': ' + t, gap: 1 }] : [];
        }
        // A link laid out as a block (a card): the link goes on its heading or its one paragraph, else on a line after it.
        if (tag === 'A' && md && el.href && !/^(javascript|data):/i.test(el.href)) {
          const list = blocksOf(el, up);
          if (!list.length) return [];
          const href = url(el.href), first = list[0].s;
          const heading = /^(#{1,6} )([^\n]+)$/.exec(first);
          if (heading) list[0] = { s: `${heading[1]}[${heading[2]}](${href})`, gap: list[0].gap };
          else if (list.length === 1 && !first.includes('\n') && !/^([-*>|`!]|\d+\\?[.)]\s)/.test(first)) list[0] = { s: `[${first}](${href})`, gap: list[0].gap };
          else list.push({ s: `[link](${href})`, gap: 1 });
          return list;
        }
        return blocksOf(el, up);
      };

      const up = stateOf(root);
      if (up.why) note(up.why, root, root, root.textContent);
      let out = up.why && !o.all ? '' : join(isBlock(root, V.style(root)) ? renderBlock(root, up) : [{ s: finish(renderInline(root, up, false)), gap: 1 }]);
      if (md && mainOnly && out && !/^# /m.test(out)) {
        const title = flat(document.title);
        if (title) out = '# ' + escapeInline(title) + '\n\n' + out;
      }
      const result = { text: out, title: document.title, from, hidden: report() };
      if (mainOnly) result.clutter = { blocks: clutterBlocks, chars: clutterChars };
      return result;
    })
    """#
}
