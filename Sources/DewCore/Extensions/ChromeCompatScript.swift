import Foundation

/// Generates the JavaScript compatibility layer injected into every staged extension (MV3 Service Workers,
/// MV2 background pages/scripts, extension popups/options/tabs) as well as the Chrome Web Store install bridge.
public enum ChromeCompatScript {
  public static let webStoreHandlerName = "dewWebStore"

  public static func runtimeShim(
    extensionID: String,
    metadataManagedDefaultsJSON: String?,
    defaultSidePanelPath: String?,
    requestedPermissions: [String]
  ) -> String {
    let managedLiteral = metadataManagedDefaultsJSON ?? "{}"
    let sidePanelLiteral: String
    if let defaultSidePanelPath,
       let jsonData = try? JSONSerialization.data(withJSONObject: [defaultSidePanelPath]),
       let arrStr = String(data: jsonData, encoding: .utf8),
       arrStr.count >= 2 {
      sidePanelLiteral = String(arrStr.dropFirst().dropLast())
    } else {
      sidePanelLiteral = "null"
    }
    let permsData = (try? JSONSerialization.data(withJSONObject: requestedPermissions)) ?? Data("[]".utf8)
    let permsLiteral = String(data: permsData, encoding: .utf8) ?? "[]"

    return """
    (() => {
      if (globalThis.__dewCompatInitialized) return;
      globalThis.__dewCompatInitialized = true;

      const EXT_ID = \(jsonStringLiteral(extensionID));
      const MANAGED_DEFAULTS = \(managedLiteral);
      const DEFAULT_SIDE_PANEL = \(sidePanelLiteral);
      const REQUESTED_PERMISSIONS = new Set(\(permsLiteral));
      const BRIDGE_HOST = '__dew_compat__';

      const targets = [];
      if (typeof globalThis.chrome === 'object' && globalThis.chrome) targets.push(globalThis.chrome);
      if (typeof globalThis.browser === 'object' && globalThis.browser && globalThis.browser !== globalThis.chrome) {
        targets.push(globalThis.browser);
      }
      if (targets.length === 0) return;

      const primary = globalThis.chrome || globalThis.browser;
      const rt = primary.runtime;
      const origSendNative = rt && typeof rt.sendNativeMessage === 'function' ? rt.sendNativeMessage.bind(rt) : null;
      const origConnectNative = rt && typeof rt.connectNative === 'function' ? rt.connectNative.bind(rt) : null;

      // WebKit's C++ native methods return `undefined` or throw when detached (e.g., `const getURL = browser.runtime.getURL`
      // in uBlock Origin MV2's vapi-common.js). Pre-bind core methods onto their owning namespace safely.
      function bindMethods(ns, methodNames) {
        if (!ns) return;
        for (const name of methodNames) {
          if (typeof ns[name] === 'function') {
            try {
              const bound = ns[name].bind(ns);
              Object.defineProperty(ns, name, { configurable: true, writable: true, enumerable: true, value: bound });
            } catch (_) {}
          }
        }
      }
      for (const root of targets) {
        bindMethods(root.runtime, ['getURL', 'getManifest', 'sendMessage', 'connect', 'reload', 'openOptionsPage', 'getFrameId']);
        bindMethods(root.extension, ['getURL', 'getViews', 'getBackgroundPage', 'isAllowedIncognitoAccess', 'isAllowedFileSchemeAccess']);
        bindMethods(root.i18n, ['getMessage', 'getUILanguage', 'getAcceptLanguages', 'detectLanguage']);
      }

      let lastErrMsg = null;
      function setLastError(msg) {
        lastErrMsg = msg || null;
        for (const t of targets) {
          try {
            if (t.runtime) {
              if (msg) {
                Object.defineProperty(t.runtime, 'lastError', {
                  configurable: true,
                  enumerable: true,
                  get: () => ({ message: msg })
                });
              } else {
                Object.defineProperty(t.runtime, 'lastError', {
                  configurable: true,
                  enumerable: true,
                  get: () => undefined
                });
              }
            }
          } catch (_) {}
        }
      }

      function callHost(op, payload) {
        if (!origSendNative) {
          return Promise.reject(new Error('Native messaging bridge unavailable'));
        }
        return new Promise((resolve, reject) => {
          let settled = false;
          const req = Object.assign({ __dewCompatOp: op, __dewExtID: EXT_ID }, payload || {});
          try {
            const ret = origSendNative(BRIDGE_HOST, req, (resp) => {
              if (settled) return;
              settled = true;
              const err = rt.lastError;
              if (err && err.message) {
                reject(new Error(err.message));
              } else if (resp && resp.__dewError) {
                reject(new Error(String(resp.__dewError)));
              } else {
                resolve(resp && Object.prototype.hasOwnProperty.call(resp, '__dewValue') ? resp.__dewValue : resp);
              }
            });
            if (ret && typeof ret.then === 'function') {
              ret.then((resp) => {
                if (settled) return;
                settled = true;
                if (resp && resp.__dewError) {
                  reject(new Error(String(resp.__dewError)));
                } else {
                  resolve(resp && Object.prototype.hasOwnProperty.call(resp, '__dewValue') ? resp.__dewValue : resp);
                }
              }, (err) => {
                if (settled) return;
                settled = true;
                reject(err);
              });
            }
          } catch (err) {
            if (!settled) {
              settled = true;
              reject(err);
            }
          }
        });
      }

      function withCallback(promise, cb) {
        if (typeof cb === 'function') {
          promise.then(
            (val) => {
              setLastError(null);
              try { cb(val); } catch (_) {}
            },
            (err) => {
              setLastError(err && err.message ? err.message : String(err));
              try { cb(undefined); } catch (_) {}
              setLastError(null);
            }
          );
          return undefined;
        }
        return promise;
      }

      function makeEvent() {
        const listeners = new Set();
        return {
          addListener(fn) {
            if (typeof fn === 'function') listeners.add(fn);
          },
          removeListener(fn) {
            listeners.delete(fn);
          },
          hasListener(fn) {
            return listeners.has(fn);
          },
          hasListeners() {
            return listeners.size > 0;
          },
          _dispatch(...args) {
            let finalResult;
            for (const fn of Array.from(listeners)) {
              try {
                const res = fn(...args);
                if (res !== undefined && finalResult === undefined) finalResult = res;
              } catch (_) {}
            }
            return finalResult;
          }
        };
      }

      function defineNS(name, factory) {
        for (const root of targets) {
          if (!root[name]) {
            try {
              root[name] = factory(root);
            } catch (_) {}
          }
        }
      }

      function patchMethod(nsName, methodName, impl) {
        for (const root of targets) {
          const ns = root[nsName];
          if (ns && typeof ns[methodName] !== 'function') {
            try { ns[methodName] = impl; } catch (_) {}
          }
        }
      }

      // Wrap native messaging so __dew_compat__ stays reserved while real native hosts pass through unchanged.
      if (origSendNative) {
        for (const root of targets) {
          if (!root.runtime) continue;
          try {
            const boundOrigSend = root.runtime.sendNativeMessage ? root.runtime.sendNativeMessage.bind(root.runtime) : origSendNative;
            root.runtime.sendNativeMessage = function(application, message, responseCallback) {
              if (application === BRIDGE_HOST) {
                const err = new Error('Reserved native application name');
                return withCallback(Promise.reject(err), responseCallback);
              }
              return boundOrigSend(application, message, responseCallback);
            };
          } catch (_) {}
          if (origConnectNative) {
            try {
              const boundOrigConnect = root.runtime.connectNative ? root.runtime.connectNative.bind(root.runtime) : origConnectNative;
              root.runtime.connectNative = function(application) {
                if (application === BRIDGE_HOST) {
                  throw new Error('Reserved native application name');
                }
                return boundOrigConnect(application);
              };
            } catch (_) {}
          }
        }
      }

      // Pre-register multiplexer listeners synchronously during startup in background contexts so
      // async registrations later never hit WebKit's "only be registered during startup" error
      // (fixes Tampermonkey, Privacy Badger, and async MV3 service workers).
      const isBackgroundContext = (typeof ServiceWorkerGlobalScope !== 'undefined' && globalThis instanceof ServiceWorkerGlobalScope)
        || (typeof window !== 'undefined' && (
          (window.location && (window.location.pathname.includes('background') || window.location.pathname.includes('_generated_background_page')))
          || (typeof primary.extension?.getBackgroundPage === 'function' && (() => { try { return primary.extension.getBackgroundPage() === window; } catch (_) { return false; } })())
        ));

      const eventRegistry = new Map();

      function urlMatchesPattern(url, pattern) {
        if (!url || !pattern) return false;
        if (pattern === '<all_urls>') return true;
        if (pattern === '*://*/*') return url.startsWith('http://') || url.startsWith('https://');
        try {
          const escaped = pattern
            .replace(/[.+?^${}()|[\\]\\\\]/g, '\\\\$&')
            .replace(/\\\\\\*/g, '.*');
          return new RegExp('^' + escaped + '$').test(url);
        } catch (_) {
          return true;
        }
      }

      function installStartupMultiplexer(nsObj, eventName, options = {}) {
        const ev = nsObj && nsObj[eventName];
        if (!ev || typeof ev.addListener !== 'function') return;
        const fullKey = (options.prefix || '') + '.' + eventName;
        if (eventRegistry.has(fullKey)) return;

        const origAdd = ev.addListener.bind(ev);
        const origRemove = ev.removeListener ? ev.removeListener.bind(ev) : null;
        const origHas = ev.hasListener ? ev.hasListener.bind(ev) : null;
        const entries = new Set();

        let muxRegistered = false;
        const muxHandler = (...args) => {
          let result;
          for (const entry of Array.from(entries)) {
            if (entry.directRegistered) continue;
            try {
              if (options.isWebRequest && entry.filter && args[0] && args[0].url) {
                const urls = entry.filter.urls;
                if (Array.isArray(urls) && urls.length > 0 && !urls.some((p) => urlMatchesPattern(args[0].url, p))) {
                  continue;
                }
                const types = entry.filter.types;
                if (Array.isArray(types) && types.length > 0 && args[0].type && !types.includes(args[0].type)) {
                  continue;
                }
              }
              const r = entry.fn(...args);
              if (options.isWebRequest && r && typeof r === 'object' && (r.cancel === true || typeof r.redirectUrl === 'string')) {
                const details = args[0] || {};
                callHost('webRequestBlockRule', {
                  url: details.url || '',
                  initiator: details.initiator || details.originUrl || details.documentUrl || '',
                  type: details.type || 'other',
                  cancel: Boolean(r.cancel),
                  redirectUrl: r.redirectUrl || null
                }).catch(() => {});
                if (result === undefined) result = r;
              } else if (r !== undefined && result === undefined) {
                result = r;
              }
            } catch (_) {}
          }
          return result;
        };

        try {
          if (options.isWebRequest) {
            origAdd(muxHandler, { urls: ['<all_urls>'] });
          } else {
            origAdd(muxHandler);
          }
          muxRegistered = true;
        } catch (_) {}

        eventRegistry.set(fullKey, { entries, muxRegistered });

        const wrapEventObj = (targetEv) => {
          if (!targetEv) return;
          const rawAdd = targetEv.addListener ? targetEv.addListener.bind(targetEv) : origAdd;
          const defineEvFn = (prop, value) => {
            try {
              Object.defineProperty(targetEv, prop, { configurable: true, writable: true, enumerable: true, value });
            } catch (_) {
              try { targetEv[prop] = value; } catch (_) {}
            }
          };
          defineEvFn('addListener', function(fn, ...extraArgs) {
            if (typeof fn !== 'function') return;
            const entry = {
              fn,
              filter: options.isWebRequest ? (extraArgs[0] || null) : null,
              extraInfoSpec: options.isWebRequest ? (extraArgs[1] || null) : null,
              directRegistered: false
            };

            let wrappedFn = fn;
            if (options.isWebRequest) {
              const spec = extraArgs[1];
              const wantsBlocking = Array.isArray(spec) && spec.includes('blocking');
              wrappedFn = function(...cbArgs) {
                const res = fn(...cbArgs);
                if (wantsBlocking && res && typeof res === 'object' && (res.cancel === true || typeof res.redirectUrl === 'string')) {
                  const details = cbArgs[0] || {};
                  callHost('webRequestBlockRule', {
                    url: details.url || '',
                    initiator: details.initiator || details.originUrl || details.documentUrl || '',
                    type: details.type || 'other',
                    cancel: Boolean(res.cancel),
                    redirectUrl: res.redirectUrl || null
                  }).catch(() => {});
                }
                return res;
              };
              entry.wrappedFn = wrappedFn;
            }

            entries.add(entry);
            if (!muxRegistered || options.alsoTryDirect) {
              try {
                rawAdd(wrappedFn, ...extraArgs);
                entry.directRegistered = true;
              } catch (_) {}
            }
          });

          defineEvFn('removeListener', function(fn) {
            for (const entry of Array.from(entries)) {
              if (entry.fn === fn) {
                entries.delete(entry);
                if (entry.directRegistered && origRemove) {
                  try { origRemove(entry.wrappedFn || fn); } catch (_) {}
                }
              }
            }
          });

          defineEvFn('hasListener', function(fn) {
            for (const entry of entries) {
              if (entry.fn === fn) return true;
            }
            return origHas ? origHas(fn) : false;
          });

          if (!targetEv.hasListeners) {
            defineEvFn('hasListeners', () => entries.size > 0);
          }
        };

        for (const root of targets) {
          if (root[options.prefix] && root[options.prefix][eventName]) {
            wrapEventObj(root[options.prefix][eventName]);
          }
        }
      }

      if (isBackgroundContext) {
        const stdNamespaces = {
          tabs: ['onCreated', 'onUpdated', 'onMoved', 'onActivated', 'onHighlighted', 'onDetached', 'onAttached', 'onRemoved', 'onReplaced', 'onZoomChange'],
          windows: ['onCreated', 'onRemoved', 'onFocusChanged', 'onBoundsChanged'],
          webNavigation: ['onBeforeNavigate', 'onCommitted', 'onDOMContentLoaded', 'onCompleted', 'onErrorOccurred', 'onReferenceFragmentUpdated', 'onHistoryStateUpdated', 'onTabReplaced'],
          runtime: ['onInstalled', 'onStartup', 'onSuspend', 'onSuspendCanceled', 'onUpdateAvailable', 'onMessage', 'onMessageExternal', 'onConnect', 'onConnectExternal'],
          alarms: ['onAlarm'],
          commands: ['onCommand'],
          contextMenus: ['onClicked'],
          menus: ['onClicked', 'onShown', 'onHidden'],
          storage: ['onChanged'],
          cookies: ['onChanged'],
          permissions: ['onAdded', 'onRemoved'],
          action: ['onClicked'],
          browserAction: ['onClicked']
        };
        for (const [ns, events] of Object.entries(stdNamespaces)) {
          if (!primary[ns]) continue;
          for (const ev of events) {
            installStartupMultiplexer(primary[ns], ev, { prefix: ns });
          }
        }
        if (primary.webRequest && REQUESTED_PERMISSIONS.has('webRequest')) {
          const wrEvents = [
            'onBeforeRequest', 'onBeforeSendHeaders', 'onSendHeaders', 'onHeadersReceived',
            'onAuthRequired', 'onResponseStarted', 'onBeforeRedirect', 'onCompleted', 'onErrorOccurred'
          ];
          for (const ev of wrEvents) {
            installStartupMultiplexer(primary.webRequest, ev, { prefix: 'webRequest', isWebRequest: true, alsoTryDirect: true });
          }
        }
      }

      // Live push port from Swift host -> extension JS events.
      const hostEvents = {
        notificationsClicked: makeEvent(),
        notificationsClosed: makeEvent(),
        notificationsButtonClicked: makeEvent(),
        bookmarksCreated: makeEvent(),
        bookmarksRemoved: makeEvent(),
        bookmarksChanged: makeEvent(),
        bookmarksMoved: makeEvent(),
        historyVisited: makeEvent(),
        historyVisitRemoved: makeEvent(),
        downloadsCreated: makeEvent(),
        downloadsChanged: makeEvent(),
        downloadsErased: makeEvent(),
        sidePanelOpened: makeEvent(),
        sidePanelClosed: makeEvent(),
        webNavCreatedTarget: makeEvent(),
        managementInstalled: makeEvent(),
        managementUninstalled: makeEvent(),
        managementEnabled: makeEvent(),
        managementDisabled: makeEvent(),
        idleStateChanged: makeEvent()
      };

      if (isBackgroundContext && origConnectNative) {
        try {
          const controlPort = origConnectNative(BRIDGE_HOST);
          controlPort.onMessage.addListener((msg) => {
            if (!msg || typeof msg !== 'object') return;
            const evName = msg.__dewEvent;
            const args = Array.isArray(msg.args) ? msg.args : [];
            if (evName && hostEvents[evName]) {
              hostEvents[evName]._dispatch(...args);
            }
          });
          controlPort.postMessage({ __dewCompatHello: true, extID: EXT_ID, background: true });
        } catch (_) {}
      }

      // 1. chrome.privacy (fixes uBlock Origin MV2 startup TypeError & password managers).
      function makePrivacySetting(category, key, defaultVal) {
        const onChange = makeEvent();
        return {
          get(details, cb) {
            const p = callHost('privacy.get', { category, key, defaultValue: defaultVal, details: details || {} });
            return withCallback(p, cb);
          },
          set(details, cb) {
            const value = details ? details.value : undefined;
            const scope = details && details.scope ? details.scope : 'regular';
            const p = callHost('privacy.set', { category, key, value, scope }).then(() => {
              onChange._dispatch({ value, levelOfControl: 'controlled_by_this_extension', incognitoSpecific: false });
            });
            return withCallback(p, cb);
          },
          clear(details, cb) {
            const scope = details && details.scope ? details.scope : 'regular';
            const p = callHost('privacy.clear', { category, key, scope, defaultValue: defaultVal }).then(() => {
              onChange._dispatch({ value: defaultVal, levelOfControl: 'controllable_by_this_extension', incognitoSpecific: false });
            });
            return withCallback(p, cb);
          },
          onChange
        };
      }

      defineNS('privacy', () => ({
        network: {
          networkPredictionEnabled: makePrivacySetting('network', 'networkPredictionEnabled', true),
          webRTCIPHandlingPolicy: makePrivacySetting('network', 'webRTCIPHandlingPolicy', 'default'),
          peerConnectionEnabled: makePrivacySetting('network', 'peerConnectionEnabled', true)
        },
        services: {
          alternateErrorPagesEnabled: makePrivacySetting('services', 'alternateErrorPagesEnabled', false),
          autofillAddressEnabled: makePrivacySetting('services', 'autofillAddressEnabled', true),
          autofillCreditCardEnabled: makePrivacySetting('services', 'autofillCreditCardEnabled', true),
          autofillEnabled: makePrivacySetting('services', 'autofillEnabled', true),
          hotwordSearchEnabled: makePrivacySetting('services', 'hotwordSearchEnabled', false),
          passwordSavingEnabled: makePrivacySetting('services', 'passwordSavingEnabled', true),
          safeBrowsingEnabled: makePrivacySetting('services', 'safeBrowsingEnabled', true),
          safeBrowsingExtendedReportingEnabled: makePrivacySetting('services', 'safeBrowsingExtendedReportingEnabled', false),
          searchSuggestEnabled: makePrivacySetting('services', 'searchSuggestEnabled', false),
          spellingServiceEnabled: makePrivacySetting('services', 'spellingServiceEnabled', false),
          translationServiceEnabled: makePrivacySetting('services', 'translationServiceEnabled', true)
        },
        websites: {
          thirdPartyCookiesAllowed: makePrivacySetting('websites', 'thirdPartyCookiesAllowed', false),
          hyperlinkAuditingEnabled: makePrivacySetting('websites', 'hyperlinkAuditingEnabled', false),
          referrersEnabled: makePrivacySetting('websites', 'referrersEnabled', true),
          protectedContentEnabled: makePrivacySetting('websites', 'protectedContentEnabled', true),
          doNotTrackEnabled: makePrivacySetting('websites', 'doNotTrackEnabled', false),
          topicsEnabled: makePrivacySetting('websites', 'topicsEnabled', false),
          fledgeEnabled: makePrivacySetting('websites', 'fledgeEnabled', false),
          adMeasurementEnabled: makePrivacySetting('websites', 'adMeasurementEnabled', false),
          privacySandboxEnabled: makePrivacySetting('websites', 'privacySandboxEnabled', false)
        },
        IPHandlingPolicy: {
          DEFAULT: 'default',
          DEFAULT_PUBLIC_AND_PRIVATE_INTERFACES: 'default_public_and_private_interfaces',
          DEFAULT_PUBLIC_INTERFACE_ONLY: 'default_public_interface_only',
          DISABLE_NON_PROXIED_UDP: 'disable_non_proxied_udp'
        }
      }));

      // 2. chrome.storage.managed
      if (primary.storage && !primary.storage.managed) {
        const managedArea = {
          get(keys, cb) {
            const fn = typeof keys === 'function' ? keys : cb;
            const queryKeys = typeof keys === 'function' ? null : keys;
            const p = new Promise((resolve) => {
              if (queryKeys === null || queryKeys === undefined) {
                resolve(Object.assign({}, MANAGED_DEFAULTS));
              } else if (typeof queryKeys === 'string') {
                resolve(Object.prototype.hasOwnProperty.call(MANAGED_DEFAULTS, queryKeys)
                  ? { [queryKeys]: MANAGED_DEFAULTS[queryKeys] }
                  : {});
              } else if (Array.isArray(queryKeys)) {
                const out = {};
                for (const k of queryKeys) {
                  if (Object.prototype.hasOwnProperty.call(MANAGED_DEFAULTS, k)) out[k] = MANAGED_DEFAULTS[k];
                }
                resolve(out);
              } else if (typeof queryKeys === 'object') {
                const out = {};
                for (const [k, def] of Object.entries(queryKeys)) {
                  out[k] = Object.prototype.hasOwnProperty.call(MANAGED_DEFAULTS, k) ? MANAGED_DEFAULTS[k] : def;
                }
                resolve(out);
              } else {
                resolve({});
              }
            });
            return withCallback(p, fn);
          },
          getBytesInUse(keys, cb) {
            const fn = typeof keys === 'function' ? keys : cb;
            return withCallback(Promise.resolve(0), fn);
          },
          set(_items, cb) { return withCallback(Promise.reject(new Error('storage.managed is read-only')), cb); },
          remove(_keys, cb) { return withCallback(Promise.reject(new Error('storage.managed is read-only')), cb); },
          clear(cb) { return withCallback(Promise.reject(new Error('storage.managed is read-only')), cb); }
        };
        for (const root of targets) {
          if (root.storage && !root.storage.managed) {
            try { root.storage.managed = managedArea; } catch (_) {}
          }
        }
      }

      // 3. chrome.runtime, chrome.webRequest & chrome.webNavigation missing properties/methods
      for (const root of targets) {
        if (!root.runtime) continue;
        for (const evName of ['onUpdateAvailable', 'onSuspend', 'onSuspendCanceled', 'onRestartRequired', 'onBrowserUpdateAvailable']) {
          if (!root.runtime[evName]) {
            try { Object.defineProperty(root.runtime, evName, { configurable: true, writable: true, value: makeEvent() }); } catch (_) {}
          }
        }
        if (typeof root.runtime.getPlatformInfo !== 'function') {
          try {
            Object.defineProperty(root.runtime, 'getPlatformInfo', {
              configurable: true, writable: true,
              value: (cb) => withCallback(Promise.resolve({ os: 'mac', arch: 'arm64', nacl_arch: 'arm' }), cb)
            });
          } catch (_) {}
        }
        if (typeof root.runtime.requestUpdateCheck !== 'function') {
          try {
            Object.defineProperty(root.runtime, 'requestUpdateCheck', {
              configurable: true, writable: true,
              value: (cb) => withCallback(Promise.resolve({ status: 'no_update' }), cb)
            });
          } catch (_) {}
        }
      }

      if (primary.webRequest) {
        const wrConstants = {
          ResourceType: {
            MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame', STYLESHEET: 'stylesheet',
            SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object',
            XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report',
            MEDIA: 'media', WEBSOCKET: 'websocket', WEBBUNDLE: 'webbundle', OTHER: 'other'
          },
          OnBeforeRequestOptions: { BLOCKING: 'blocking', REQUEST_BODY: 'requestBody', EXTRA_HEADERS: 'extraHeaders' },
          OnBeforeSendHeadersOptions: { REQUEST_HEADERS: 'requestHeaders', BLOCKING: 'blocking', EXTRA_HEADERS: 'extraHeaders' },
          OnSendHeadersOptions: { REQUEST_HEADERS: 'requestHeaders', EXTRA_HEADERS: 'extraHeaders' },
          OnHeadersReceivedOptions: { BLOCKING: 'blocking', RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' },
          OnAuthRequiredOptions: { RESPONSE_HEADERS: 'responseHeaders', BLOCKING: 'blocking', ASYNC_BLOCKING: 'asyncBlocking', EXTRA_HEADERS: 'extraHeaders' },
          OnResponseStartedOptions: { RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' },
          OnCompletedOptions: { RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' },
          OnErrorOccurredOptions: { EXTRA_HEADERS: 'extraHeaders' }
        };
        for (const root of targets) {
          if (!root.webRequest) continue;
          for (const [key, val] of Object.entries(wrConstants)) {
            if (!root.webRequest[key]) {
              try {
                Object.defineProperty(root.webRequest, key, { configurable: true, writable: true, enumerable: true, value: val });
              } catch (_) {
                try { root.webRequest[key] = val; } catch (_) {}
              }
            }
          }
          if (root.webRequest.MAX_HANDLER_BEHAVIOR_CHANGED_CALLS_PER_10_MINUTES === undefined) {
            try {
              Object.defineProperty(root.webRequest, 'MAX_HANDLER_BEHAVIOR_CHANGED_CALLS_PER_10_MINUTES', {
                configurable: true, writable: true, enumerable: true, value: 20
              });
            } catch (_) {}
          }
        }
        patchMethod('webRequest', 'handlerBehaviorChanged', (cb) => withCallback(Promise.resolve(), cb));
      }

      // Wrap chrome.alarms.create so passing trailing callbacks or `(alarmInfo, callback)` works without
      // WebKit throwing "The 'info' value is invalid, because an object is expected" (fixes uBO MV2 alarms).
      if (primary.alarms && typeof primary.alarms.create === 'function') {
        const origAlarmsCreate = primary.alarms.create.bind(primary.alarms);
        for (const root of targets) {
          if (!root.alarms || typeof root.alarms.create !== 'function') continue;
          try {
            Object.defineProperty(root.alarms, 'create', {
              configurable: true,
              writable: true,
              enumerable: true,
              value: function(nameOrInfo, infoOrCb, maybeCb) {
                let name;
                let info;
                let cb;
                if (typeof nameOrInfo === 'string') {
                  name = nameOrInfo;
                  if (typeof infoOrCb === 'function') {
                    cb = infoOrCb;
                    info = {};
                  } else {
                    info = infoOrCb && typeof infoOrCb === 'object' ? infoOrCb : {};
                    if (typeof maybeCb === 'function') cb = maybeCb;
                  }
                } else {
                  info = nameOrInfo && typeof nameOrInfo === 'object' ? nameOrInfo : {};
                  if (typeof infoOrCb === 'function') cb = infoOrCb;
                  else if (typeof maybeCb === 'function') cb = maybeCb;
                }
                const p = name !== undefined ? origAlarmsCreate(name, info) : origAlarmsCreate(info);
                return withCallback(Promise.resolve(p), cb);
              }
            });
          } catch (_) {}
        }
      }

      if (primary.webNavigation && !primary.webNavigation.onCreatedNavigationTarget) {
        for (const root of targets) {
          if (root.webNavigation && !root.webNavigation.onCreatedNavigationTarget) {
            try { root.webNavigation.onCreatedNavigationTarget = hostEvents.webNavCreatedTarget; } catch (_) {}
          }
        }
      }

      // 4. action / browserAction extensions (badge text color + user settings).
      for (const actionNS of ['action', 'browserAction']) {
        if (!primary[actionNS]) continue;
        patchMethod(actionNS, 'setBadgeTextColor', (details, cb) => {
          return withCallback(callHost('action.setBadgeTextColor', details || {}), cb);
        });
        patchMethod(actionNS, 'getBadgeTextColor', (details, cb) => {
          return withCallback(callHost('action.getBadgeTextColor', details || {}), cb);
        });
        patchMethod(actionNS, 'getUserSettings', (cb) => {
          return withCallback(Promise.resolve({ isOnToolbar: true }), cb);
        });
      }

      // 5. chrome.sidePanel
      defineNS('sidePanel', () => ({
        setOptions(options, cb) {
          return withCallback(callHost('sidePanel.setOptions', options || {}), cb);
        },
        getOptions(options, cb) {
          const fn = typeof options === 'function' ? options : cb;
          const opts = typeof options === 'function' ? {} : (options || {});
          return withCallback(callHost('sidePanel.getOptions', Object.assign({ defaultPath: DEFAULT_SIDE_PANEL }, opts)), fn);
        },
        setPanelBehavior(behavior, cb) {
          return withCallback(callHost('sidePanel.setPanelBehavior', behavior || {}), cb);
        },
        getPanelBehavior(cb) {
          return withCallback(callHost('sidePanel.getPanelBehavior', {}), cb);
        },
        open(options, cb) {
          return withCallback(callHost('sidePanel.open', options || {}), cb);
        },
        close(options, cb) {
          return withCallback(callHost('sidePanel.close', options || {}), cb);
        },
        onOpened: hostEvents.sidePanelOpened,
        onClosed: hostEvents.sidePanelClosed
      }));

      // 6. chrome.offscreen
      defineNS('offscreen', () => ({
        Reason: {
          TESTING: 'TESTING',
          AUDIO_PLAYBACK: 'AUDIO_PLAYBACK',
          IFRAME_SCRIPTING: 'IFRAME_SCRIPTING',
          DOM_SCRAPING: 'DOM_SCRAPING',
          BLOBS: 'BLOBS',
          DOM_PARSER: 'DOM_PARSER',
          USER_MEDIA: 'USER_MEDIA',
          DISPLAY_MEDIA: 'DISPLAY_MEDIA',
          WEB_RTC: 'WEB_RTC',
          CLIPBOARD: 'CLIPBOARD',
          LOCAL_STORAGE: 'LOCAL_STORAGE',
          WORKERS: 'WORKERS',
          BATTERY_STATUS: 'BATTERY_STATUS',
          MATCH_MEDIA: 'MATCH_MEDIA',
          GEOLOCATION: 'GEOLOCATION'
        },
        createDocument(params, cb) {
          return withCallback(callHost('offscreen.createDocument', params || {}), cb);
        },
        closeDocument(cb) {
          return withCallback(callHost('offscreen.closeDocument', {}), cb);
        },
        hasDocument(cb) {
          return withCallback(callHost('offscreen.hasDocument', {}), cb);
        }
      }));

      // 7. chrome.notifications
      defineNS('notifications', () => ({
        TemplateType: { BASIC: 'basic', IMAGE: 'image', LIST: 'list', PROGRESS: 'progress' },
        PermissionLevel: { GRANTED: 'granted', DENIED: 'denied' },
        create(notificationId, options, cb) {
          let id = notificationId;
          let opts = options;
          let fn = cb;
          if (typeof notificationId === 'object') {
            fn = options;
            opts = notificationId;
            id = '';
          }
          return withCallback(callHost('notifications.create', { notificationId: id || '', options: opts || {} }), fn);
        },
        update(notificationId, options, cb) {
          return withCallback(callHost('notifications.update', { notificationId, options: options || {} }), cb);
        },
        clear(notificationId, cb) {
          return withCallback(callHost('notifications.clear', { notificationId }), cb);
        },
        getAll(cb) {
          return withCallback(callHost('notifications.getAll', {}), cb);
        },
        getPermissionLevel(cb) {
          return withCallback(Promise.resolve('granted'), cb);
        },
        onClosed: hostEvents.notificationsClosed,
        onClicked: hostEvents.notificationsClicked,
        onButtonClicked: hostEvents.notificationsButtonClicked,
        onPermissionLevelChanged: makeEvent(),
        onShowSettings: makeEvent()
      }));

      // 8. chrome.bookmarks (backed directly by Dew's ShelfItem tree)
      defineNS('bookmarks', () => ({
        MAX_WRITE_OPERATIONS_PER_HOUR: 1000000,
        MAX_SUSTAINED_WRITE_OPERATIONS_PER_MINUTE: 1000000,
        get(idOrIdList, cb) { return withCallback(callHost('bookmarks.get', { ids: idOrIdList }), cb); },
        getChildren(id, cb) { return withCallback(callHost('bookmarks.getChildren', { id }), cb); },
        getRecent(numberOfItems, cb) { return withCallback(callHost('bookmarks.getRecent', { count: numberOfItems }), cb); },
        getTree(cb) { return withCallback(callHost('bookmarks.getTree', {}), cb); },
        getSubTree(id, cb) { return withCallback(callHost('bookmarks.getSubTree', { id }), cb); },
        search(query, cb) { return withCallback(callHost('bookmarks.search', { query }), cb); },
        create(bookmark, cb) { return withCallback(callHost('bookmarks.create', bookmark || {}), cb); },
        move(id, destination, cb) { return withCallback(callHost('bookmarks.move', { id, destination: destination || {} }), cb); },
        update(id, changes, cb) { return withCallback(callHost('bookmarks.update', { id, changes: changes || {} }), cb); },
        remove(id, cb) { return withCallback(callHost('bookmarks.remove', { id }), cb); },
        removeTree(id, cb) { return withCallback(callHost('bookmarks.removeTree', { id }), cb); },
        onCreated: hostEvents.bookmarksCreated,
        onRemoved: hostEvents.bookmarksRemoved,
        onChanged: hostEvents.bookmarksChanged,
        onMoved: hostEvents.bookmarksMoved,
        onChildrenReordered: makeEvent(),
        onImportBegan: makeEvent(),
        onImportEnded: makeEvent()
      }));

      // 9. chrome.history (backed by Dew's HistoryStore)
      defineNS('history', () => ({
        search(query, cb) { return withCallback(callHost('history.search', query || {}), cb); },
        getVisits(details, cb) { return withCallback(callHost('history.getVisits', details || {}), cb); },
        addUrl(details, cb) { return withCallback(callHost('history.addUrl', details || {}), cb); },
        deleteUrl(details, cb) { return withCallback(callHost('history.deleteUrl', details || {}), cb); },
        deleteRange(range, cb) { return withCallback(callHost('history.deleteRange', range || {}), cb); },
        deleteAll(cb) { return withCallback(callHost('history.deleteAll', {}), cb); },
        onVisited: hostEvents.historyVisited,
        onVisitRemoved: hostEvents.historyVisitRemoved
      }));

      // 10. chrome.downloads (backed by Dew's DownloadsModel)
      defineNS('downloads', () => ({
        DangerType: {
          FILE: 'file', URL: 'url', CONTENT: 'content', UNCOMMON: 'uncommon',
          HOST: 'host', UNWANTED: 'unwanted', SAFE: 'safe', ACCEPTED: 'accepted'
        },
        InterruptReason: {
          FILE_FAILED: 'FILE_FAILED', USER_CANCELED: 'USER_CANCELED', NETWORK_FAILED: 'NETWORK_FAILED', SERVER_FAILED: 'SERVER_FAILED'
        },
        State: { IN_PROGRESS: 'in_progress', INTERRUPTED: 'interrupted', COMPLETE: 'complete' },
        download(options, cb) { return withCallback(callHost('downloads.download', options || {}), cb); },
        search(query, cb) { return withCallback(callHost('downloads.search', query || {}), cb); },
        pause(downloadId, cb) { return withCallback(callHost('downloads.pause', { downloadId }), cb); },
        resume(downloadId, cb) { return withCallback(callHost('downloads.resume', { downloadId }), cb); },
        cancel(downloadId, cb) { return withCallback(callHost('downloads.cancel', { downloadId }), cb); },
        erase(query, cb) { return withCallback(callHost('downloads.erase', query || {}), cb); },
        open(downloadId) { callHost('downloads.open', { downloadId }).catch(() => {}); },
        show(downloadId) { callHost('downloads.show', { downloadId }).catch(() => {}); },
        showDefaultFolder() { callHost('downloads.showDefaultFolder', {}).catch(() => {}); },
        getFileIcon(downloadId, options, cb) {
          const fn = typeof options === 'function' ? options : cb;
          return withCallback(Promise.resolve(''), fn);
        },
        setUiOptions(_options, cb) { return withCallback(Promise.resolve(), cb); },
        setShelfEnabled(_enabled) {},
        onCreated: hostEvents.downloadsCreated,
        onErased: hostEvents.downloadsErased,
        onChanged: hostEvents.downloadsChanged,
        onDeterminingFilename: hostEvents.downloadsCreated
      }));

      // 11. chrome.management
      defineNS('management', () => ({
        LaunchType: { OPEN_AS_REGULAR_TAB: 'OPEN_AS_REGULAR_TAB', OPEN_AS_PINNED_TAB: 'OPEN_AS_PINNED_TAB', OPEN_AS_WINDOW: 'OPEN_AS_WINDOW', OPEN_FULL_SCREEN: 'OPEN_FULL_SCREEN' },
        ExtensionType: { EXTENSION: 'extension', HOSTED_APP: 'hosted_app', PACKAGED_APP: 'packaged_app', LEGACY_PACKAGED_APP: 'legacy_packaged_app', THEME: 'theme' },
        getAll(cb) { return withCallback(callHost('management.getAll', {}), cb); },
        get(id, cb) { return withCallback(callHost('management.get', { id }), cb); },
        getSelf(cb) { return withCallback(callHost('management.getSelf', {}), cb); },
        getPermissionWarningsById(id, cb) { return withCallback(callHost('management.getPermissionWarningsById', { id }), cb); },
        getPermissionWarningsByManifest(manifestStr, cb) {
          return withCallback(callHost('management.getPermissionWarningsByManifest', { manifestStr }), cb);
        },
        setEnabled(id, enabled, cb) { return withCallback(callHost('management.setEnabled', { id, enabled }), cb); },
        uninstall(id, options, cb) {
          const fn = typeof options === 'function' ? options : cb;
          const opts = typeof options === 'function' ? {} : (options || {});
          return withCallback(callHost('management.uninstall', { id, showConfirmDialog: Boolean(opts.showConfirmDialog) }), fn);
        },
        uninstallSelf(options, cb) {
          const fn = typeof options === 'function' ? options : cb;
          const opts = typeof options === 'function' ? {} : (options || {});
          return withCallback(callHost('management.uninstall', { id: EXT_ID, showConfirmDialog: Boolean(opts.showConfirmDialog) }), fn);
        },
        onInstalled: hostEvents.managementInstalled,
        onUninstalled: hostEvents.managementUninstalled,
        onEnabled: hostEvents.managementEnabled,
        onDisabled: hostEvents.managementDisabled
      }));

      // 12. chrome.browsingData
      defineNS('browsingData', () => {
        const clearKind = (types, options, cb) => {
          const fn = typeof options === 'function' ? options : cb;
          const opts = typeof options === 'function' ? {} : (options || {});
          return withCallback(callHost('browsingData.remove', { dataToRemove: types, options: opts }), fn);
        };
        return {
          settings(cb) {
            return withCallback(Promise.resolve({ options: { originTypes: { unprotectedWeb: true } }, dataToRemove: {}, dataRemovalPermitted: { cache: true, cookies: true, history: true, localStorage: true } }), cb);
          },
          remove(options, dataToRemove, cb) {
            return withCallback(callHost('browsingData.remove', { options: options || {}, dataToRemove: dataToRemove || {} }), cb);
          },
          removeCache(o, cb) { return clearKind({ cache: true }, o, cb); },
          removeCacheStorage(o, cb) { return clearKind({ cacheStorage: true }, o, cb); },
          removeCookies(o, cb) { return clearKind({ cookies: true }, o, cb); },
          removeDownloads(o, cb) { return clearKind({ downloads: true }, o, cb); },
          removeFormData(o, cb) { return clearKind({ formData: true }, o, cb); },
          removeHistory(o, cb) { return clearKind({ history: true }, o, cb); },
          removeIndexedDB(o, cb) { return clearKind({ indexedDB: true }, o, cb); },
          removeLocalStorage(o, cb) { return clearKind({ localStorage: true }, o, cb); },
          removePasswords(o, cb) { return clearKind({ passwords: true }, o, cb); },
          removeServiceWorkers(o, cb) { return clearKind({ serviceWorkers: true }, o, cb); },
          removeWebSQL(o, cb) { return clearKind({ webSQL: true }, o, cb); }
        };
      });

      // 13. Commonly probed auxiliary Chrome namespaces
      defineNS('search', () => ({
        Disposition: { CURRENT_TAB: 'CURRENT_TAB', NEW_TAB: 'NEW_TAB', NEW_WINDOW: 'NEW_WINDOW' },
        query(queryInfo, cb) { return withCallback(callHost('search.query', queryInfo || {}), cb); }
      }));

      defineNS('topSites', () => ({
        get(cb) { return withCallback(callHost('topSites.get', {}), cb); }
      }));

      defineNS('idle', () => ({
        IdleState: { ACTIVE: 'active', IDLE: 'idle', LOCKED: 'locked' },
        queryState(detectionIntervalInSeconds, cb) {
          return withCallback(callHost('idle.queryState', { interval: detectionIntervalInSeconds }), cb);
        },
        setDetectionInterval(_interval) {},
        getAutoLockDelay(cb) { return withCallback(Promise.resolve(0), cb); },
        onStateChanged: hostEvents.idleStateChanged
      }));

      defineNS('power', () => ({
        Level: { SYSTEM: 'system', DISPLAY: 'display' },
        requestKeepAwake(_level) {},
        releaseKeepAwake() {},
        reportActivity(cb) { return withCallback(Promise.resolve(), cb); }
      }));

      defineNS('fontSettings', () => ({
        getFontList(cb) {
          const fonts = [
            { fontId: 'San Francisco', displayName: 'San Francisco' },
            { fontId: 'Helvetica Neue', displayName: 'Helvetica Neue' },
            { fontId: 'Times New Roman', displayName: 'Times New Roman' },
            { fontId: 'SF Mono', displayName: 'SF Mono' },
            { fontId: 'Menlo', displayName: 'Menlo' }
          ];
          return withCallback(Promise.resolve(fonts), cb);
        },
        getFont(details, cb) { return withCallback(Promise.resolve({ fontId: 'Helvetica Neue', levelOfControl: 'controllable_by_this_extension' }), cb); },
        setFont(_details, cb) { return withCallback(Promise.resolve(), cb); },
        clearFont(_details, cb) { return withCallback(Promise.resolve(), cb); },
        getDefaultFontSize(_details, cb) { return withCallback(Promise.resolve({ pixelSize: 16, levelOfControl: 'controllable_by_this_extension' }), cb); },
        setDefaultFontSize(_details, cb) { return withCallback(Promise.resolve(), cb); },
        clearDefaultFontSize(_details, cb) { return withCallback(Promise.resolve(), cb); },
        getMinimumFontSize(_details, cb) { return withCallback(Promise.resolve({ pixelSize: 0, levelOfControl: 'controllable_by_this_extension' }), cb); },
        onFontChanged: makeEvent(),
        onDefaultFontSizeChanged: makeEvent(),
        onMinimumFontSizeChanged: makeEvent()
      }));

      defineNS('tabGroups', () => ({
        Color: { GREY: 'grey', BLUE: 'blue', RED: 'red', YELLOW: 'yellow', GREEN: 'green', PINK: 'pink', PURPLE: 'purple', CYAN: 'cyan', ORANGE: 'orange' },
        TAB_GROUP_ID_NONE: -1,
        get(groupId, cb) { return withCallback(Promise.reject(new Error('No tab group with id: ' + groupId)), cb); },
        query(_queryInfo, cb) { return withCallback(Promise.resolve([]), cb); },
        update(_groupId, _updateProperties, cb) { return withCallback(Promise.resolve(null), cb); },
        move(_groupId, _moveProperties, cb) { return withCallback(Promise.resolve(null), cb); },
        onCreated: makeEvent(),
        onUpdated: makeEvent(),
        onMoved: makeEvent(),
        onRemoved: makeEvent()
      }));

      defineNS('sessions', () => ({
        MAX_SESSION_RESULTS: 25,
        getRecentlyClosed(_filter, cb) {
          const fn = typeof _filter === 'function' ? _filter : cb;
          return withCallback(Promise.resolve([]), fn);
        },
        getDevices(_filter, cb) {
          const fn = typeof _filter === 'function' ? _filter : cb;
          return withCallback(Promise.resolve([]), fn);
        },
        restore(_sessionId, cb) { return withCallback(Promise.resolve({}), cb); },
        onChanged: makeEvent()
      }));

      defineNS('omnibox', () => ({
        setDefaultSuggestion(_suggestion) {},
        onInputStarted: makeEvent(),
        onInputChanged: makeEvent(),
        onInputEntered: makeEvent(),
        onInputCancelled: makeEvent(),
        onDeleteSuggestion: makeEvent()
      }));

      if (primary.declarativeNetRequest) {
        patchMethod('declarativeNetRequest', 'isRegexSupported', (regexOptions, cb) => {
          const regex = regexOptions && regexOptions.regex;
          let isSupported = true;
          let reason;
          try {
            new RegExp(regex, regexOptions && regexOptions.isCaseSensitive ? '' : 'i');
          } catch (_) {
            isSupported = false;
            reason = 'syntaxError';
          }
          return withCallback(Promise.resolve(reason ? { isSupported, reason } : { isSupported }), cb);
        });
      }
    })();
    """
  }

  /// User script injected into `chromewebstore.google.com` and `chrome.google.com/webstore` pages so
  /// clicking "Add to Chrome" / "Add to Dew" (even when CWS disables the button for WebKit UA) triggers Dew's
  /// native install prompt and CRX installer.
  public static let webStorePageScript: String = """
  (() => {
    if (window.__dewWebStoreBridge) return;
    window.__dewWebStoreBridge = true;
    const isStoreHost = location.hostname === 'chromewebstore.google.com'
      || (location.hostname === 'chrome.google.com' && location.pathname.startsWith('/webstore'));
    if (!isStoreHost) return;

    function extractExtensionID() {
      const m = location.pathname.match(/\\/([a-p]{32})(?:[\\/?#]|$)/);
      return m ? m[1] : null;
    }

    function extractTitle() {
      const h1 = document.querySelector('h1');
      if (h1 && h1.textContent && h1.textContent.trim()) return h1.textContent.trim();
      return document.title.replace(/ - Chrome Web Store.*$/i, '').trim();
    }

    function findAddButton(el) {
      let cur = el;
      for (let i = 0; i < 6 && cur; i++) {
        if (cur.tagName === 'BUTTON' || cur.getAttribute?.('role') === 'button') {
          const txt = (cur.textContent || '').trim().toLowerCase();
          if (txt.includes('add to chrome') || txt.includes('use in chrome') || txt.includes('add to dew') || txt.includes('get')) {
            return cur;
          }
        }
        cur = cur.parentElement;
      }
      return null;
    }

    function enableStoreButtons() {
      const id = extractExtensionID();
      if (!id) return;
      document.querySelectorAll('button[disabled], [role="button"][aria-disabled="true"]').forEach((btn) => {
        const txt = (btn.textContent || '').trim().toLowerCase();
        if (txt.includes('add to chrome') || txt.includes('use in chrome')) {
          btn.disabled = false;
          btn.removeAttribute('disabled');
          btn.setAttribute('aria-disabled', 'false');
          btn.style.pointerEvents = 'auto';
          btn.style.opacity = '1';
          btn.style.cursor = 'pointer';
        }
      });
    }

    document.addEventListener('click', (ev) => {
      const btn = findAddButton(ev.target);
      const id = extractExtensionID();
      if (!btn || !id) return;
      ev.preventDefault();
      ev.stopPropagation();
      const title = extractTitle();
      try {
        window.webkit?.messageHandlers?.\(webStoreHandlerName)?.postMessage({
          action: 'install',
          id,
          name: title || id
        });
      } catch (_) {}
    }, true);

    const observer = new MutationObserver(() => enableStoreButtons());
    if (document.documentElement) {
      observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true });
    }
    enableStoreButtons();
  })();
  """

  private static func jsonStringLiteral(_ value: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: [value]),
          let text = String(data: data, encoding: .utf8),
          text.count >= 2 else { return "\"\"" }
    return String(text.dropFirst().dropLast())
  }
}
