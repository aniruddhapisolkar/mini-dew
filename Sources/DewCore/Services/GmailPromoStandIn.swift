import Foundation

/// Gmail's promo request, answered by Dew when an ad blocker refuses it.
///
/// Gmail holds back every change it saves (`/sync/u/0/i/s`: Mark as unread, archive, labels) until a startup job,
/// `PromotionalContentStartupJob`, finishes, and that job waits for its promo request
/// (`POST https://mail-ads.google.com/mail/u/<n>/adsfe/main_jspb`). An ad blocker refuses the request, so the job waits
/// out its 30 s timeout, and a change made meanwhile shows on the page but is never saved: Mark as unread "does nothing".
///
/// The script lets the request go out as usual. Only when it fails as a network error (what a blocker's refusal looks
/// like to the page) does Gmail get, instead of the failure, a reply with nothing in it: an empty message at the
/// request's own field, the shape of Gmail's real reply. The job then finishes at once and changes save. Everything else
/// is Gmail's own, so Gmail does what it does without Dew whenever the request isn't refused (no blocker, or the blocker
/// off for the site), isn't this request (another address, method or body), Gmail no longer listens the way the script
/// expects, or Gmail doesn't take the reply (then: the 30 s wait, as without the script).
public enum GmailPromoStandIn {
  /// With any ad blocker (Dew's or another extension picked as the ad blocker); none with "None".
  public static func applies(adBlocker: String) -> Bool {
    adBlocker != ExtensionDefaults.off
  }

  public static let matches = ["https://mail.google.com/*"]

  /// Main world, main frame, before Gmail's scripts. Wraps `XMLHttpRequest.prototype.open` / `send` / `abort` (Gmail
  /// sends the request with XHR, its handler in `onreadystatechange`), and only for that request: a `POST` to
  /// `https://mail-ads.google.com/mail/u/<n>/adsfe/main_jspb` (an absolute address, as Gmail gives it), a JSON array
  /// body with something in it, a text or JSON response type, and a handler in `onreadystatechange` at `send`. When its request ends with status 0 (a network error, not an abort),
  /// that handler sees status 200 and the stand-in. `standInReply` is the reply, kept apart so tests can swap it.
  public static let source = #"""
  (() => {
    if (window.__dewGmailPromoStandIn) return;
    Object.defineProperty(window, '__dewGmailPromoStandIn', { value: true });
    const XHR = window.XMLHttpRequest;
    if (!XHR || !XHR.prototype) return;
    const proto = XHR.prototype;
    const open = proto.open, send = proto.send, abort = proto.abort;
    if (typeof open !== 'function' || typeof send !== 'function' || typeof abort !== 'function') return;
    const requests = new WeakMap();
    const promoURL = /^(https:)?\/\/mail-ads\.google\.com\/mail\/u\/\d+\/adsfe\/main_jspb([?#]|$)/;
    const isPromo = (method, url) => String(method).toUpperCase() === 'POST' && promoURL.test(String(url));
    const standInReply = (field) => {
      const reply = new Array(field).fill(null);
      reply.push([]);
      return JSON.stringify(reply);
    };
    // The reply for a request body, or null: a JSON array with something in it.
    const replyFor = (body) => {
      if (typeof body !== 'string') return null;
      let request;
      try { request = JSON.parse(body); } catch (e) { return null; }
      if (!Array.isArray(request)) return null;
      const field = request.findIndex((v) => v !== null && v !== undefined);
      return field < 0 ? null : standInReply(field);
    };
    const overrides = ['status', 'statusText', 'responseText', 'response', 'getResponseHeader', 'getAllResponseHeaders'];
    proto.open = function (method, url) {
      // An answered request's object opened again is the browser's own again.
      const before = requests.get(this);
      if (before && before.answered) for (const name of overrides) delete this[name];
      requests.set(this, isPromo(method, url) ? { aborted: false, answered: false } : null);
      return open.apply(this, arguments);
    };
    proto.abort = function () {
      const request = requests.get(this);
      if (request) request.aborted = true;
      return abort.apply(this, arguments);
    };
    proto.send = function (body) {
      const request = requests.get(this);
      const reply = request ? replyFor(body) : null;
      const handler = reply === null ? null : this.onreadystatechange;
      const type = this.responseType;
      if (typeof handler === 'function' && (type === '' || type === 'text' || type === 'json')) {
        const xhr = this;
        this.onreadystatechange = function () {
          if (xhr.readyState === 4 && xhr.status === 0 && !request.aborted && !request.answered) {
            request.answered = true;
            const own = (name, value) => Object.defineProperty(xhr, name, { configurable: true, get: () => value });
            own('status', 200);
            own('statusText', 'OK');
            own('responseText', reply);
            own('response', type === 'json' ? JSON.parse(reply) : reply);
            const contentType = 'application/json; charset=utf-8';
            Object.defineProperty(xhr, 'getResponseHeader', { configurable: true,
              value: (name) => String(name).toLowerCase() === 'content-type' ? contentType : null });
            Object.defineProperty(xhr, 'getAllResponseHeaders', { configurable: true,
              value: () => 'content-type: ' + contentType + '\r\n' });
          }
          return handler.apply(this, arguments);
        };
      }
      return send.apply(this, arguments);
    };
  })();
  """#

  public static let userScript = UserScript(name: "dew-gmail-promo-stand-in", source: source, injectionTime: .documentStart,
                                            allFrames: false, matches: matches)
}
