import DewCore
import WebKit

/// What Dew runs in a WebKit page, in its own content world (`WebKitPageScripts.world`): the page's scripts never see it
/// and can't post to its message handlers. DOM events reach every world, so it hears the page's media elements:
/// - protected playback's failures (`ProtectedPlaybackReport`, judged by `ProtectedPlaybackClassifier`), only on an
///   element proven FairPlay for its current source: its own `encrypted` event had FairPlay's init data (`sinf` / `skd`;
///   `cenc`, `keyids`, `webm` and others prove nothing), or it fired the legacy `webkitneedkey`; `emptied` / `loadstart`
///   (another source) undo it. The page's `requestMediaKeySystemAccess`,
///   `generateRequest` and key statuses aren't seen from here (they're the page's own objects; Chromium's watcher sees
///   them). On such an element: its `error` while it has media keys (with whether it still had a source), WebKit's
///   legacy `webkitkeyerror`, and a stall: a key wait (`waitingforkey`, or the FairPlay proof itself: encrypted media
///   with no key yet), then for `ProtectedPlaybackClassifier.webKitKeyWaitSeconds` no `playing` / `canplay` /
///   `loadeddata`, no `readyState` of HAVE_FUTURE_DATA or more and no progress, per source; only time the page is visible
///   and the element asked to play counts (paused, the clock stops and `play` goes on from there; hidden, it stops and
///   coming back starts the whole wait again); a seek, another source or the element leaving the document ends it. Only the browser's own events (`isTrusted`);
/// - what the page plays (`media`): a video, a protected video (one with media keys: no snapshot is taken of the page
///   then), and sound;
/// - each document's media session (`dewSession`, the player card's: `WebKitMediaSessions`), and its play / pause;
/// - the first edit typed into a field of the document (`edit`): the funnel's unsaved-input check; said again when the
///   document comes back from the back/forward cache (its commit is a new one for the app);
/// - the first paint (`painted`): two animation frames after its document committed, so the view shows once there's
///   something in it;
/// - each frame's editable focus (`focus`, `WebKitFocusScript`): a field with the keyboard holds Dew's single-key
///   shortcuts back, as on a Chromium page.
@MainActor
enum WebKitPageScripts {
  static let world = WKContentWorld.world(name: "dew")
  /// Message handlers in `world`.
  static let drmHandler = "dewDRM"
  static let mediaHandler = "dewMedia"
  static let editHandler = "dewEdit"
  static let sessionHandler = "dewSession"
  /// The watcher's play / pause for its document's session (`WebKitBrowserHandle.mediaControl`), in `world`.
  static func mediaControl(_ action: String, document: String) -> String {
    "window.__dewMediaControl && window.__dewMediaControl('\(action)', '\(document)')"
  }
  static let focusHandler = "dewFocus"

  static var userScripts: [WKUserScript] {
    [WKUserScript(source: watcher, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world),
     WKUserScript(source: WebKitFocusScript.source(handler: focusHandler), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)]
  }

  /// Resolves after two animation frames (the page drew once), or after 1.5 s.
  static let twoFrames = """
  return await new Promise(r => { const t = setTimeout(() => r(false), 1500); \
  requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(t); r(true); })); });
  """

  /// Picture in Picture in or out (`WebKitBrowserHandle.togglePictureInPicture`), the way a Chromium page's toggle does
  /// it: out when the document has one; else the main frame's videos (shadow roots too) that can go, heard first, then
  /// one the page didn't mark (a muted hero loop marked `disablePictureInPicture` never beats a paused main video), playing
  /// before paused, then the largest; out of the page's fullscreen first. Says what it did: 'exited',
  /// 'entered', 'no-video' or 'failed'. A video the page marked `disablePictureInPicture` goes too: that asks the page's
  /// own controls not to offer it, and this is the person's own command (Netflix's player sets it).
  static let togglePictureInPicture = """
  const pip = v => v.webkitPresentationMode === 'picture-in-picture';
  const all = [];
  const collect = root => { root.querySelectorAll('video').forEach(v => all.push(v));
    root.querySelectorAll('*').forEach(e => { if (e.shadowRoot) collect(e.shadowRoot); }); };
  collect(document);
  const current = document.pictureInPictureElement || all.find(pip);
  if (current) {
    if (document.pictureInPictureElement) await document.exitPictureInPicture(); else current.webkitSetPresentationMode('inline');
    return 'exited';
  }
  const can = v => v.readyState > 0 &&
    (!v.webkitSupportsPresentationMode || v.webkitSupportsPresentationMode('picture-in-picture'));
  const vids = all.filter(can);
  if (!vids.length) return 'no-video';
  const area = v => { const r = v.getBoundingClientRect(); return r.width * r.height; };
  const heard = v => !v.paused && !v.muted && v.volume > 0 ? 1 : 0;
  const plain = v => v.disablePictureInPicture ? 0 : 1;
  vids.sort((a, b) => heard(b) - heard(a) || plain(b) - plain(a) || (b.paused ? 0 : 1) - (a.paused ? 0 : 1) || area(b) - area(a));
  if (document.fullscreenElement || document.webkitFullscreenElement) {
    await (document.exitFullscreen ? document.exitFullscreen() : document.webkitExitFullscreen());
    await new Promise(r => setTimeout(r, 500));
  }
  try { await vids[0].requestPictureInPicture(); return 'entered'; } catch (e) {}
  try { vids[0].webkitSetPresentationMode('picture-in-picture'); return 'entered'; } catch (e) { return 'failed'; }
  """

  /// Automatic Picture in Picture, the page left playing (`WebKitBrowserHandle.enterPictureInPictureAutomatically`): only
  /// the main frame's video heard now (playing, not muted, volume above 0; shadow roots too), drawn at least 100 × 100,
  /// the largest of them; never in the page's fullscreen, never over a video already in Picture in Picture. It only opens
  /// one. Says 'entered' (only once the video floats) or 'none'. A video the page marked `disablePictureInPicture` goes
  /// too, as with Dew's toggle.
  static let enterPictureInPictureAutomatically = """
  const all = [];
  const collect = root => { root.querySelectorAll('video').forEach(v => all.push(v));
    root.querySelectorAll('*').forEach(e => { if (e.shadowRoot) collect(e.shadowRoot); }); };
  collect(document);
  if (document.pictureInPictureElement || document.fullscreenElement || document.webkitFullscreenElement
      || all.some(v => v.webkitPresentationMode === 'picture-in-picture')) return 'none';
  const area = v => { const r = v.getBoundingClientRect(); return r.width >= 100 && r.height >= 100 ? r.width * r.height : 0; };
  const can = v => !v.webkitSupportsPresentationMode || v.webkitSupportsPresentationMode('picture-in-picture');
  const vids = all.filter(v => v.readyState > 0 && !v.paused && !v.ended && !v.muted && v.volume > 0 && can(v) && area(v) > 0);
  if (!vids.length) return 'none';
  vids.sort((a, b) => area(b) - area(a));
  const v = vids[0];
  try { await v.requestPictureInPicture(); return 'entered'; } catch (e) {}
  // WebKit's own call says nothing back: 'entered' only once the video is in Picture in Picture (its change, or 1.5 s).
  try {
    const changed = new Promise(r => { v.addEventListener('webkitpresentationmodechanged', r, { once: true }); setTimeout(r, 1500); });
    v.webkitSetPresentationMode('picture-in-picture');
    await changed;
  } catch (e) {}
  return v.webkitPresentationMode === 'picture-in-picture' ? 'entered' : 'none';
  """

  /// The main frame's video out of Picture in Picture, never in (`WebKitBrowserHandle.exitPictureInPicture` while the
  /// page is in fullscreen).
  static let leavePictureInPicture = """
  (() => { try {
    if (document.pictureInPictureElement) { document.exitPictureInPicture().catch(() => {}); return; }
    document.querySelectorAll('video').forEach(v => { if (v.webkitPresentationMode === 'picture-in-picture') v.webkitSetPresentationMode('inline'); });
  } catch (e) {} })()
  """

  static var watcher: String {
    """
    (() => {
      const STALL_MS = \(Int(ProtectedPlaybackClassifier.webKitKeyWaitSeconds * 1000));
      const handlers = (window.webkit && window.webkit.messageHandlers) || {};
      const post = (name, o) => { try { handlers[name] && handlers[name].postMessage(JSON.stringify(o)); } catch (e) {} };
      let told = 0;
      const tell = o => { if (told++ < 20) { o.trusted = true; post('\(drmHandler)', o); } };
      const isMedia = el => el instanceof HTMLMediaElement;
      const keysOf = el => !!(el.mediaKeys || el.webkitKeys);
      // A player emptying its element (`src = ''`) fails with code 4 and no source left.
      const hasSource = el => el.getAttribute('src') !== '' && !!(el.currentSrc || el.srcObject);
      // Elements proven FairPlay, and how: 'sinf' / 'skd' (their own `encrypted` event), 'legacy' (`webkitneedkey`).
      const fairPlay = new WeakMap();
      const keySystem = el => fairPlay.get(el) === 'legacy' ? ((el.webkitKeys && el.webkitKeys.keySystem) || 'com.apple.fps.1_0') : 'com.apple.fps';
      document.addEventListener('encrypted', e => {
        const t = String((e.isTrusted && e.initDataType) || '').toLowerCase();
        if (isMedia(e.target) && (t === 'sinf' || t === 'skd')) fairPlay.set(e.target, t);
      }, true);
      document.addEventListener('webkitneedkey', e => { if (e.isTrusted && isMedia(e.target)) fairPlay.set(e.target, 'legacy'); }, true);
      // The proof is the source's: a player that empties its element or loads another source proves FairPlay again.
      for (const t of ['emptied', 'loadstart']) document.addEventListener(t, e => { if (isMedia(e.target)) fairPlay.delete(e.target); }, true);
      document.addEventListener('webkitkeyerror', e => {
        if (e.isTrusted && fairPlay.has(e.target)) tell({ kind: 'legacy-key-error', keySystem: keySystem(e.target) });
      }, true);
      const once = new WeakSet();
      document.addEventListener('error', e => {
        const el = e.target;
        if (!e.isTrusted || !isMedia(el) || !el.error || once.has(el.error) || !fairPlay.has(el)) return;
        once.add(el.error);
        tell({ kind: 'media-error', code: el.error.code, keys: keysOf(el), source: hasSource(el), keySystem: keySystem(el) });
      }, true);
      // A stall is counted per source from its key wait (the FairPlay proof, `waitingforkey`); what says the key came
      // (or the wait is over) ends it.
      const ends = ['playing', 'canplay', 'loadeddata', 'timeupdate', 'seeking', 'emptied', 'loadstart'];
      const stalls = new WeakMap();
      // The watched players, held weakly: one taken out of the document while paused (no timer then) can go at once,
      // without waiting for the next visibilitychange.
      const watched = new Set();
      document.addEventListener('visibilitychange', e => {
        for (const ref of watched) { const el = ref.deref(), w = el && stalls.get(el); if (w) w.arm(e); else watched.delete(ref); }
      }, true);
      const watchStall = el => {
        if (stalls.has(el) || !fairPlay.has(el)) return;
        const src = el.currentSrc, ref = new WeakRef(el);
        let since = 0, counted = 0, at = el.currentTime, timer = 0;
        // The clock runs only while the page shows and the element is asked to play. A pause keeps what was counted
        // (play goes on from there); hiding the page or coming back starts the whole wait again. An element taken
        // out of the document lets the watch go.
        const arm = e => {
          if (timer) counted += performance.now() - since;
          clearTimeout(timer);
          timer = 0;
          if (!el.isConnected) return end();
          if (e && e.type === 'visibilitychange') counted = 0;
          if (document.hidden || el.paused) return;
          since = performance.now(); at = el.currentTime;
          timer = setTimeout(check, Math.max(0, STALL_MS - counted) + 50);
        };
        const on = e => { if (e.type !== 'timeupdate' || el.currentTime > at + 0.1) end(); };
        const end = () => {
          clearTimeout(timer);
          for (const t of ends) el.removeEventListener(t, on, true);
          for (const t of ['play', 'pause']) el.removeEventListener(t, arm, true);
          watched.delete(ref);
          stalls.delete(el);
        };
        const check = () => {
          if (!el.isConnected || el.currentSrc !== src || el.readyState >= 3 || el.currentTime > at + 0.1) return end();
          if (document.hidden || el.paused) return arm();
          const ms = Math.round(counted + performance.now() - since);
          if (ms < STALL_MS) { timer = setTimeout(check, STALL_MS - ms + 50); return; }
          tell({ kind: 'stall', stalledMs: ms, advanced: false, paused: el.paused, hidden: document.hidden, keySystem: keySystem(el) });
          end();
        };
        for (const t of ends) el.addEventListener(t, on, true);
        for (const t of ['play', 'pause']) el.addEventListener(t, arm, true);
        watched.add(ref);
        stalls.set(el, { arm, end });
        arm();
      };
      // Encrypted media with no key yet waits from its proof (a refused license often never reaches `waitingforkey`).
      for (const t of ['encrypted', 'webkitneedkey', 'waitingforkey'])
        document.addEventListener(t, e => { if (e.isTrusted && isMedia(e.target)) watchStall(e.target); }, true);
      // The first edit (the funnel's unsaved-input check): typed, pasted, cut or dropped by the person. Conservative: any
      // trusted `input` / `beforeinput` counts, whatever its target (`composedPath()[0]`: inside an open shadow root;
      // a closed root's field shows as its host, any element), unless that target is plainly no field: a slider (a
      // player's seek or volume). Counting too much only shows the bar instead of switching by itself.
      let edited = false;
      const plainlyNoField = t => t instanceof HTMLInputElement && t.type === 'range';
      const onEdit = e => {
        if (edited || !e.isTrusted) return;
        if (plainlyNoField(e.composedPath()[0] || e.target)) return;
        edited = true;
        post('\(editHandler)', {});
      };
      for (const t of ['beforeinput', 'input']) document.addEventListener(t, onEdit, true);
      // Back from the back/forward cache: the app's commit for it starts clean, so what was typed is said again.
      window.addEventListener('pageshow', e => { if (e.persisted && edited) post('\(editHandler)', {}); }, true);
      // What plays: reported when it changes. With it, the document's media session (`sessionHandler`,
      // `WebKitMediaSessions`), kept as a Chromium page's observer keeps it (`kMediaObserver`): a session starts with
      // sound the person could hear from an element (not one under 5 s: a chat's ding), follows that element while it's
      // paused, and ends when it has ended, been emptied or left the page, unless the player is already loading what's
      // next (a source, or the page still says it has media). Title and artist are what the page told
      // `navigator.mediaSession`. Unlike Chromium's: no Web Audio session and no next / previous (the page's own
      // AudioContext and action handlers aren't seen from this world), and elements in shadow roots or out of the
      // document are seen only when their events reach the document.
      const docId = Math.random().toString(36).slice(2, 10) + Date.now().toString(36);
      const known = new Set();
      let current = null, lastPlayer = null, lastSession = 'null';
      const clip = v => (typeof v === 'string' ? v : '').slice(0, 200);
      const audibleNow = el => !el.paused && !el.ended && el.readyState > 1 && !el.muted && el.volume > 0;
      const hasSrc = el => { try { return !!(el.getAttribute('src') || el.srcObject || el.querySelector('source[src]')); } catch (e) { return false; } };
      const declaresMedia = () => { try { return !!(navigator.mediaSession && navigator.mediaSession.metadata); } catch (e) { return false; } };
      const loadingNext = el => !el.ended && !el.error && el.readyState < 3 && el.isConnected && (hasSrc(el) || declaresMedia());
      const session = () => {
        if (!current) return null;
        let title = '', artist = '';
        try { const m = navigator.mediaSession && navigator.mediaSession.metadata; if (m) { title = clip(m.title); artist = clip(m.artist); } } catch (e) {}
        const video = current.tagName === 'VIDEO' && current.isConnected && current.readyState > 0 && !current.disablePictureInPicture &&
          document.pictureInPictureEnabled;
        return { p: !current.paused && !current.ended ? 1 : 0, t: title, a: artist, c: video ? 1 : 0 };
      };
      const tellSession = force => {
        const now = JSON.stringify(session());
        if (now === lastSession && !force) return;
        lastSession = now;
        post('\(sessionHandler)', { d: docId, s: JSON.parse(now) });
      };
      // The card's play / pause, for this document's session only.
      Object.defineProperty(window, '__dewMediaControl', { configurable: true, value: (action, d) => {
        const el = current || lastPlayer;
        if (d !== docId || !el) return;
        if (action === 'play') { const r = el.play(); if (r && r.catch) r.catch(() => {}); } else if (action === 'pause') el.pause();
      } });
      let last = '', pending = false, lookAgain = 0;
      const compute = () => {
        pending = false;
        let video = false, prot = false, audible = false, sounding = null;
        const els = new Set(known);
        document.querySelectorAll('video,audio').forEach(el => els.add(el));
        els.forEach(el => {
          if (!el.isConnected) { known.delete(el); if (current === el) current = null; return; }
          const playing = !el.paused && !el.ended && el.readyState > 1;
          if (el.tagName === 'VIDEO' && playing) video = true;
          if (el.tagName === 'VIDEO' && keysOf(el)) prot = true;
          if (playing && !el.muted && el.volume > 0) {
            audible = true;
            if (!(el.duration < 5) && (!sounding || el === current)) sounding = el;
          }
        });
        const now = (video ? '1' : '0') + (prot ? '1' : '0') + (audible ? '1' : '0');
        if (now !== last) { last = now; post('\(mediaHandler)', { v: video, p: prot, a: audible }); }
        if (sounding && !(current && audibleNow(current))) current = sounding;
        if (current && (current.ended || current.readyState === 0) && !loadingNext(current)) { lastPlayer = current; current = null; }
        if (!current && lastPlayer) { if (loadingNext(lastPlayer)) current = lastPlayer; else if (!lastPlayer.isConnected) lastPlayer = null; }
        if (current) lastPlayer = null;
        tellSession(false);
        // Looked at again every 2 s while something plays or a session lasts: its metadata, or its element leaving the
        // page, says nothing. With nothing playing and no session, no timer: the media events above start it again.
        const looks = (last !== '' && last !== '000') || lastSession !== 'null';
        if (looks && !lookAgain) lookAgain = setInterval(schedule, 2000);
        else if (!looks && lookAgain) { clearInterval(lookAgain); lookAgain = 0; }
      };
      const schedule = () => { if (!pending) { pending = true; setTimeout(compute, 50); } };
      const onMedia = e => { if (isMedia(e.target)) known.add(e.target); schedule(); };
      for (const t of ['play', 'playing', 'pause', 'ended', 'emptied', 'volumechange', 'loadeddata', 'loadedmetadata', 'encrypted',
                       'waitingforkey', 'durationchange', 'canplay', 'loadstart'])
        document.addEventListener(t, onMedia, true);
      // The document goes (a frame taken out, the page left): its session ends; back from the back/forward cache, it's
      // said again.
      window.addEventListener('pagehide', () => { if (lastSession !== 'null') post('\(sessionHandler)', { d: docId, s: null }); }, true);
      window.addEventListener('pageshow', e => { if (e.persisted) tellSession(true); }, true);
    })();
    """
  }
}
