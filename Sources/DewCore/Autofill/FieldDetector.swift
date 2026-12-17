import Foundation

/// The shared form-field detector: one script that says what each field on a page is for (a login's username or
/// current / new / confirm password, a one-time code, a name, an address line, a card number…). Dew's page scripts on
/// the Mac (`PasswordsPageScript`, and the saved addresses / cards script) and the iOS app's WKWebView run the same
/// source.
///
/// Where it comes from:
/// - Address, contact and card fields: a JavaScript port of Chromium's local autofill heuristics — its public regex
///   patterns (`FieldDetectorPatterns.swift`, generated from Chromium's `legacy_regex_patterns.json`, BSD license) and
///   the order and sequence rules of its field parsers (`components/autofill/core/browser/form_parsing/`:
///   `form_field_parser.cc` pass order and the three-distinct-types rule, `email_`, `phone_`, `address_`,
///   `credit_card_` and `name_field_parser.cc`), Chromium 154.0.8037.58, simplified where noted in the script.
/// - Login fields: Dew's own rules (Chromium's password manager leans on Google's server predictions for these, which
///   Dew's engine doesn't have), shaped after `password_manager/core/browser/form_parsing/form_data_parser.cc`:
///   `autocomplete` first, then labels, then how many password fields a form has.
/// - A few labels Chromium's public patterns miss (Japanese furigana, 番地 and building lines, Brazil's "Celular",
///   India's "Flat, House no." and landmark lines), marked "Dew addition" in the script.
///
/// The script defines `window.__dewFields` once per JavaScript world (a second copy returns at once), frozen:
///
/// ```js
/// __dewFields.version                 // 1
/// __dewFields.field(element)          // {type, group, section, format} or null for a field the detector doesn't know
/// __dewFields.formFields(element)     // [{element, type, group, section, format}] for every classified field in the
///                                     //   element's form (its <form>, or all form-less fields of the document)
/// __dewFields.classify(root)          // the same for every form under `root` (a Document or Element; default
///                                     //   `document`), in document order
/// __dewFields.watch({tick, eager})    // the page's one shared field watch (below); returns { wake() }
/// __dewFields.engineWake()            // patch 0026: the engine's form signal (a no-op without the native path)
/// __dewFields.native                  // true when the engine's signal is on for this page (`dew.nativeFormSignal`)
/// __dewFields.ENGINE                  // the tick argument of an engine wake
/// __dewFields.stats()                 // {native, engineWakes, built, observing}, for tests and diagnostics
/// __dewFields.follow(el, moved)       // calls moved() when el moves in the viewport or changes size; { stop() }
/// ```
///
/// `watch` is how the login and the address / card scripts learn that the page changed, so a frame running both
/// pays for one watch, not two (each script's own page-wide MutationObserver cost Speedometer about half a point on the
/// M4, measured 2026-11-14). The watch starts at DOMContentLoaded with its first subscriber. On a
/// change it calls every subscriber's `tick(records)` at once, then lets go of the page for 100 ms (a disconnected
/// observer makes the engine record nothing) and calls `tick(null)` when it looks again, so a page that keeps changing
/// costs at most about ten ticks a second and a still page none. While a subscriber's `eager()` is true, every change is delivered at once with its records,
/// as before; a subscriber whose `eager()` may have turned true calls `wake()`. A page coming back into view gets the
/// look it was waiting for straight away. Without the native path below, the login script is always eager (a sign-in
/// that shows for a moment, or a form the page fills in and takes away, must be seen as it happens), so in a frame
/// running it the watch never rests
/// and both scripts get every change at once, as with their own observers: the saving is the one observer instead of
/// two. The rest only applies to a frame running the address / card script alone, which Dew doesn't ship today
/// (`PasswordsSystem.userScripts` adds it only beside the login script; `DEW_ENGINE_SKIP_SCRIPTS=dew-passwords` does).
///
/// The native path (Chromium patch 0026, `docs/engine-cef-patches/pending/0026-COVERAGE.md`): when the
/// renderer sets `window.dew.nativeFormSignal = 1` before the scripts, Blink's form signal makes the engine call
/// `engineWake()` once per frame per batch of changes, from a posted task. The page-wide observer is then attached only
/// while a subscriber is eager (there is no rest timer), and `engineWake()` ticks every subscriber with
/// `ENGINE`, meaning a form, input or select was added, moved, re-associated or taken away. One wake also runs after
/// the page's own DOMContentLoaded handlers. The login script is eager only while it watches a field, or while the
/// frame has a password box it doesn't watch (a sign-in shown later), and keeps its own narrow `type` observer for a
/// box that turns into a password box. Two cases design B sees are missed there, and both are accepted: a sign-in
/// the page fills and takes away before the engine's wake runs (0026-COVERAGE.md). Without the flag nothing here changes.
///
/// `type` is a `FieldType` raw value, `group` a `FieldGroup` raw value. `section` tells apart two addresses in one form
/// (`"shipping"`, `"billing"`, an `autocomplete` `section-*` name, or `"1"`, `"2"`… when a type repeats); `format` is
/// set for card expiry fields (`"MM/YY"`, `"MM/YYYY"`, `"MMYY"`, `"YY"`, `"YYYY"`…). Fields are classified when
/// asked, from the page as it is then (nothing is cached across calls, no DOM is changed, nothing is posted).
/// Each frame classifies its own fields: card fields alone in a sub-frame (a payment provider's iframe) still count.
public enum FieldDetector {
  public static let version = 1

  /// The detector script. Prepend it to a page script that uses `window.__dewFields` (it is a no-op when already
  /// defined in that world).
  public static let source: String = scriptHead + chromiumPatterns + scriptBody

  /// The detector as the shared prelude of Dew's login and address / card scripts (`UserScript.prelude`): a frame
  /// running both evaluates it once (with a copy in each script, every frame would parse this ~60 KB twice, the second
  /// copy only returning at its guard).
  public static let prelude = UserScript.Prelude(name: "dew-fields", source: source)
}

/// What a field is for. Raw values are the HTML `autocomplete` tokens where one exists; the rest follow the same style.
public enum FieldType: String, CaseIterable, Codable, Sendable {
  // Login (`FieldGroup.login`)
  case username
  case currentPassword = "current-password"
  case newPassword = "new-password"
  /// The second "new password" box of a sign-up or change-password form (HTML has no token for it).
  case confirmPassword = "confirm-password"
  // One-time code (`FieldGroup.oneTimeCode`)
  case oneTimeCode = "one-time-code"
  // Contact (`FieldGroup.contact`)
  case name
  case honorificPrefix = "honorific-prefix"
  case givenName = "given-name"
  case additionalName = "additional-name"
  case familyName = "family-name"
  /// Phonetic (furigana) names on Japanese forms.
  case givenNamePhonetic = "given-name-phonetic"
  case familyNamePhonetic = "family-name-phonetic"
  case email
  case tel
  case telCountryCode = "tel-country-code"
  case telAreaCode = "tel-area-code"
  /// The number without country code (after a separate country code field).
  case telNational = "tel-national"
  case telLocal = "tel-local"
  case telLocalPrefix = "tel-local-prefix"
  case telLocalSuffix = "tel-local-suffix"
  case telExtension = "tel-extension"
  // Address (`FieldGroup.address`)
  case organization
  case streetAddress = "street-address"
  case addressLine1 = "address-line1"
  case addressLine2 = "address-line2"
  case addressLine3 = "address-line3"
  case streetName = "street-name"
  case houseNumber = "house-number"
  case apartment
  /// State, province, prefecture.
  case addressLevel1 = "address-level1"
  /// City, town.
  case addressLevel2 = "address-level2"
  /// Neighborhood, district (Brazil's bairro).
  case addressLevel3 = "address-level3"
  case postalCode = "postal-code"
  case country
  case landmark
  // Card (`FieldGroup.card`)
  case ccName = "cc-name"
  case ccGivenName = "cc-given-name"
  case ccFamilyName = "cc-family-name"
  case ccNumber = "cc-number"
  /// Month and year in one field; see `format`.
  case ccExp = "cc-exp"
  case ccExpMonth = "cc-exp-month"
  case ccExpYear = "cc-exp-year"
  case ccCsc = "cc-csc"
  case ccType = "cc-type"
  // Other
  /// A search box: never a username or an address.
  case search

  public var group: FieldGroup {
    switch self {
    case .username, .currentPassword, .newPassword, .confirmPassword: return .login
    case .oneTimeCode: return .oneTimeCode
    case .name, .honorificPrefix, .givenName, .additionalName, .familyName, .givenNamePhonetic, .familyNamePhonetic, .email,
         .tel, .telCountryCode, .telNational, .telAreaCode, .telLocal, .telLocalPrefix, .telLocalSuffix, .telExtension:
      return .contact
    case .organization, .streetAddress, .addressLine1, .addressLine2, .addressLine3, .streetName, .houseNumber, .apartment,
         .addressLevel1, .addressLevel2, .addressLevel3, .postalCode, .country, .landmark:
      return .address
    case .ccName, .ccGivenName, .ccFamilyName, .ccNumber, .ccExp, .ccExpMonth, .ccExpYear, .ccCsc, .ccType: return .card
    case .search: return .search
    }
  }
}

public enum FieldGroup: String, CaseIterable, Codable, Sendable {
  case login
  case oneTimeCode = "one-time-code"
  case contact
  case address
  case card
  case search
}

extension FieldDetector {
  // swiftlint:disable line_length
  static let scriptHead = #"""
(function () {
  'use strict';
  if (window.__dewFields) return;
  var PATTERNS =
"""#

  static let scriptBody = #"""
;
  var CTRL = { text: 1, tel: 2, number: 4, select: 8, search: 16, textarea: 32, password: 64, email: 128 };
  var MAX_FIELDS = 200; // Chromium extracts at most 200 fields per form (kMaxExtractableFields)
  var compiled = {};

  // --- Dew additions: labels Chromium's public patterns miss (measured 2026-11-09) ----------------------------------
  var EXTRA = {
    PHONE: [['celular|telem[óo]vel|m[óo]vil|handy|portable|携帯|手机|휴대', null, 3, 7, 1.2]],
    ADDRESS_LINE_1: [['flat.*house|house\\s*no|番地|丁目', null, 3, 49, 1.1]],
    ADDRESS_LINE_2: [['建物|マンション|部屋番号|building\\s*name', null, 3, 49, 1.1]],
    LANDMARK: [['landmark|ref[êe]r[êe]ncia|punto de referencia', null, 3, 1, 1.1]],
    ALT_FAMILY: [['^セイ|^せい|姓.*(フリガナ|ふりがな|カナ|かな)|(フリガナ|ふりがな|カナ).*姓|last.*(kana|phonetic|furigana)|family.*phonetic', null, 3, 1, 1.2]],
    ALT_GIVEN: [['^メイ|^めい|名.*(フリガナ|ふりがな|カナ|かな)|(フリガナ|ふりがな|カナ).*名|first.*(kana|phonetic|furigana)|given.*phonetic', null, 3, 1, 1.2]],
    // Chromium's OTP parser is off by default (kAutofillEnableOneTimeCodeHeuristics); its pattern plus Dew's.
    OTP: [['otp|one.?time|verification.?code|verify.?code|confirmation.?code|security.?code|sms.?code|auth(entication)?.?code|login.?code|2fa|mfa|totp|six.?digit|6.?digit|\\bcode\\b|código|code de (vérification|sécurité)|bestätigungscode|sicherheitscode|確認コード|認証コード|验证码|인증', 'card|cvc|cvv|csc|promo|coupon|gift|zip|post|pin.?code|discount|voucher', 3, 7, 1.0]]
  };
  // --- Dew's login patterns (Chromium's password manager relies on server predictions here) -------------------------
  var LOGIN = {
    confirm: /confirm|repeat|retype|re-?enter|again|verify|re.?type|wiederhol|bestätig|confirmer|répéter|confirmar|repetir|conferma|ripeti|bevestig|herhaal|powtórz|potwierd|повтор|подтвер|確認|再入力|もう一度|确认|再次|重复|확인|다시/i,
    fresh: /new|create|choose|set.?up|^set|neu|nouveau|nouvelle|nuev|nuov|nieuw|nowe|новый|新しい|新密码|新的|새 |새로운|signup|sign.?up|register|registr/i,
    current: /current|old|existing|aktuell|bisherig|alt(es)?\b|actuel|ancien|actual|anterior|attuale|vecchi|huidig|oud|obecne|текущ|стар|現在|旧|当前|原密码|현재|기존/i,
    user: /user|login|log.?in|logon|sign.?in|e.?mail|mail|account|acct|identifier|ident|loginfmt|member|customer.?(id|number)|phone|mobile|benutzer|anmelde|utilisateur|identifiant|usuario|usuári|correo|utente|gebruiker|użytkownik|пользовател|логин|почт|ユーザー|メール|アカウント|用户|账号|帐号|邮箱|아이디|이메일/i,
    newsletter: /newsletter|subscri|mailing.?list|sign.?up for|stay (up to date|in touch|informed)|updates|special offers|deals|promotions|abonn|suscri|inscreva|iscriviti|aanmelden voor|подпис|購読|ニュースレター|订阅|구독/i,
    // Words on a login step's button; and login words that are more than "email" in a field's name.
    step: /\bnext\b|continue|sign.?in|log.?in|logon|weiter|anmelden|suivant|continuer|connexion|siguiente|continuar|iniciar sesi|entrar|avanti|accedi|volgende|inloggen|dalej|zaloguj|далее|войти|次へ|ログイン|下一步|继续|登录|登入|다음|로그인/i,
    strongUser: /user|login|logon|signin|sign_in|identifier|loginfmt|account|acct|member|benutzer|utilisateur|identifiant|usuario|usuári|utente|gebruiker|пользовател|логин|ユーザー|アカウント|用户|账号|帐号|아이디/i,
    // A sign-up form's words, and a login form's: a form with both (a "Create account" button beside "Sign in") is a login.
    signup: /sign.?up|\bregister\b|registration|create (an |your |new )?account|\bjoin\b|registrieren|registrierung|konto erstellen|s'inscrire|inscription|inscrivez|cr[ée]er (un )?compte|crear (una )?cuenta|reg[ií]strate|registrarse|criar conta|cadastr|registrati\b|registrazione|crea (un )?account|註冊|注册|会員登録|가입/i,
    signin: /sign.?in|log.?in|logon|anmelden|einloggen|connexion|se connecter|iniciar sesi|entrar|accedi|inloggen|zaloguj|войти|ログイン|登录|登入|로그인|welcome back|willkommen zurück|bon retour|bienvenido de nuevo|bem-vindo de volta|bentornat/i,
    // A "Forgot password?" link only sits by a login's password (read from links too, which formText otherwise skips).
    forgot: /forgot|reset (your )?password|can.?t sign|trouble (signing|logging)|passwort vergessen|mot de passe oubli|olvidaste|esqueceu|password dimenticata|パスワードを忘れ|忘记密码|비밀번호 찾기/i,
    // A person's name, not a username ("Nome utente" is a username though Chromium's name patterns match it).
    personName: /full|first|last|given|family|middle|vorname|nachname|pr[ée]nom|apellido|sobrenome|cognome|姓|氏名|お名前/i
  };

  function regexps(group) {
    if (compiled[group]) return compiled[group];
    var list = (PATTERNS[group] || []).concat(EXTRA[group] || []);
    compiled[group] = list.map(function (e) {
      return { p: new RegExp(e[0], 'i'), n: e[1] ? new RegExp(e[1], 'i') : null, a: e[2], c: e[3], s: e[4] };
    });
    return compiled[group];
  }
  // Chromium's FormFieldParser::Match: the label and/or name matches the positive and not the negative pattern, for a
  // control type the pattern allows. Returns the best score, 0 for no match.
  function score(f, group) {
    var best = 0, list = regexps(group);
    for (var i = 0; i < list.length; i++) {
      var e = list[i];
      if (!(e.c & f.ctrl)) continue;
      var hit = false;
      if ((e.a & 1) && f.label && e.p.test(f.label) && !(e.n && e.n.test(f.label))) hit = true;
      if (!hit && (e.a & 2) && f.name && e.p.test(f.name) && !(e.n && e.n.test(f.name))) hit = true;
      if (hit && e.s > best) best = e.s;
    }
    return best;
  }
  function is(f, group) { return !!f && score(f, group) > 0; }

  // --- Fields --------------------------------------------------------------------------------------------------------
  var SKIP_TYPES = { hidden: 1, submit: 1, button: 1, image: 1, reset: 1, checkbox: 1, radio: 1, file: 1, range: 1, color: 1,
                     date: 1, 'datetime-local': 1, time: 1, week: 1 };
  var ASCII_LOW = {
    __proto__: null,
    A:'a', B:'b', C:'c', D:'d', E:'e', F:'f', G:'g', H:'h', I:'i', J:'j', K:'k', L:'l', M:'m',
    N:'n', O:'o', P:'p', Q:'q', R:'r', S:'s', T:'t', U:'u', V:'v', W:'w', X:'x', Y:'y', Z:'z'
  };
  function asciiLower(s) {
    if (typeof s !== 'string') s = s ? String(s) : '';
    var out = '';
    for (var i = 0; i < s.length; i++) out += ASCII_LOW[s[i]] || s[i];
    return out;
  }
  function controlOf(el) {
    var tag = el.tagName;
    if (tag === 'SELECT') return el.multiple ? 0 : CTRL.select;
    if (tag === 'TEXTAREA') return CTRL.textarea;
    if (tag !== 'INPUT') return 0;
    var t = asciiLower(el.getAttribute('type') || '');
    if (SKIP_TYPES[t] === 1) return 0;
    if (t === 'password') return CTRL.password;
    if (t === 'email') return CTRL.email;
    if (t === 'tel') return CTRL.tel;
    if (t === 'number') return CTRL.number;
    if (t === 'search') return CTRL.search;
    if (t === 'month') return CTRL.text; // a card expiry (Chromium: kInputMonth)
    return CTRL.text;
  }
  var WS_CHARS = {
    __proto__: null,
    ' ': 1, '\t': 1, '\r': 1, '\n': 1, '\f': 1, '\v': 1, '\u00a0': 1, '\u1680': 1,
    '\u2000': 1, '\u2001': 1, '\u2002': 1, '\u2003': 1, '\u2004': 1, '\u2005': 1,
    '\u2006': 1, '\u2007': 1, '\u2008': 1, '\u2009': 1, '\u200a': 1, '\u2028': 1,
    '\u2029': 1, '\u202f': 1, '\u205f': 1, '\u3000': 1, '\ufeff': 1
  };
  function clean(s) {
    if (typeof s !== 'string') s = s ? String(s) : '';
    var out = '', sp = false;
    for (var i = 0; i < s.length && out.length < 200; i++) {
      var ch = s[i];
      if (WS_CHARS[ch] === 1) {
        if (out.length > 0) sp = true;
      } else {
        if (sp) { if (out.length < 200) out += ' '; sp = false; if (out.length >= 200) break; }
        out += ASCII_LOW[ch] || ch;
      }
    }
    return out;
  }
  function ownText(node) {
    // Text of a label-ish node without the text of controls inside it (a <select>'s options).
    var out = '';
    (function walk(n) {
      for (var c = n.firstChild; c; c = c.nextSibling) {
        if (c.nodeType === 3) out += ' ' + c.nodeValue;
        else if (c.nodeType === 1 && !/^(SELECT|OPTION|SCRIPT|STYLE|TEXTAREA|BUTTON)$/.test(c.tagName) && !(c.tagName === 'INPUT')) walk(c);
      }
    })(node);
    return out;
  }
  function byIds(el, attr) {
    var ids = (el.getAttribute(attr) || '').split(/\s+/), out = '', root = el.getRootNode ? el.getRootNode() : document;
    for (var i = 0; i < ids.length; i++) {
      if (!ids[i]) continue;
      var n = root.getElementById ? root.getElementById(ids[i]) : document.getElementById(ids[i]);
      if (n) out += ' ' + n.textContent;
    }
    return out;
  }
  function isControl(n) { return n.nodeType === 1 && /^(INPUT|SELECT|TEXTAREA|BUTTON)$/.test(n.tagName); }
  function hasControl(n) { return n.nodeType === 1 && (isControl(n) || !!(n.querySelector && n.querySelector('input,select,textarea,button'))); }
  // Text just before the field: preceding siblings (and the parent's, a few levels up) until another control, or the
  // previous table cell. A simplified form of Chromium's InferLabelForElement (form_autofill_util.cc).
  function precedingText(el) {
    var node = el, text = '';
    for (var depth = 0; depth < 4 && node && node !== document.body; depth++) {
      for (var s = node.previousSibling; s; s = s.previousSibling) {
        if (s.nodeType === 3) { text = s.nodeValue + ' ' + text; continue; }
        if (s.nodeType !== 1) continue;
        if (hasControl(s)) return text; // another control: what came after it, if anything, is this field's
        if (/^(SCRIPT|STYLE)$/.test(s.tagName)) continue;
        text = ownText(s) + ' ' + text;
        if (clean(text).length > 60) return text;
      }
      if (clean(text)) return text;
      var parent = node.parentNode;
      if (!parent || parent.nodeType !== 1) break;
      if (parent.tagName === 'TD' || parent.tagName === 'TH') {
        var cell = parent.previousElementSibling;
        if (cell && !hasControl(cell)) return ownText(cell);
      }
      if (parent.tagName === 'DD') {
        var dt = parent.previousElementSibling;
        if (dt && dt.tagName === 'DT') return ownText(dt);
      }
      if (parent.tagName === 'FORM' || parent.tagName === 'FIELDSET') break;
      node = parent;
    }
    return text;
  }
  function labelOf(el) {
    var t = '';
    if (el.labels && el.labels.length) for (var i = 0; i < el.labels.length; i++) t += ' ' + ownText(el.labels[i]);
    // A <label> labels only its first control; the others inside it still read its text (Chromium's enclosing label).
    if (!clean(t) && el.closest) { var enclosing = el.closest('label'); if (enclosing) t = ownText(enclosing); }
    if (!clean(t) && el.hasAttribute('aria-labelledby')) t = byIds(el, 'aria-labelledby');
    if (!clean(t)) t = el.getAttribute('aria-label') || '';
    if (!clean(t)) t = precedingText(el);
    if (!clean(t)) t = el.getAttribute('placeholder') || '';
    if (!clean(t)) t = el.getAttribute('title') || '';
    return clean(t);
  }
  function visible(el) {
    return !!el && el.isConnected !== false && (el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0);
  }
  function describe(el) {
    var ctrl = controlOf(el);
    if (!ctrl) return null;
    var options = null;
    if (ctrl === CTRL.select) {
      options = [];
      for (var i = 0; i < el.options.length && i < 400; i++) options.push({ v: clean(el.options[i].value), t: clean(el.options[i].text) });
    }
    var placeholder = clean(el.getAttribute('placeholder'));
    return {
      el: el, ctrl: ctrl, label: labelOf(el), placeholder: placeholder,
      // Chromium's "parseable name": the name attribute, else the id.
      name: clean(el.getAttribute('name') || el.id || ''),
      ac: clean(el.getAttribute('autocomplete')), maxLength: el.maxLength > 0 ? el.maxLength : 0, options: options,
      visible: visible(el), type: null, section: '', format: '', html: false
    };
  }

  // --- autocomplete attributes (honored before any heuristic, as in Chromium) ---------------------------------------
  var AC_TYPES = {
    'username': 'username', 'current-password': 'current-password', 'new-password': 'new-password', 'one-time-code': 'one-time-code',
    'name': 'name', 'honorific-prefix': 'honorific-prefix', 'given-name': 'given-name', 'additional-name': 'additional-name',
    'family-name': 'family-name', 'email': 'email', 'tel': 'tel', 'tel-country-code': 'tel-country-code', 'tel-national': 'tel-national',
    'tel-area-code': 'tel-area-code', 'tel-local': 'tel-local', 'tel-local-prefix': 'tel-local-prefix',
    'tel-local-suffix': 'tel-local-suffix', 'tel-extension': 'tel-extension', 'organization': 'organization',
    'street-address': 'street-address', 'address-line1': 'address-line1', 'address-line2': 'address-line2',
    'address-line3': 'address-line3', 'address-level1': 'address-level1', 'address-level2': 'address-level2',
    'address-level3': 'address-level3', 'postal-code': 'postal-code', 'country': 'country', 'country-name': 'country',
    'cc-name': 'cc-name', 'cc-given-name': 'cc-given-name', 'cc-family-name': 'cc-family-name', 'cc-number': 'cc-number',
    'cc-exp': 'cc-exp', 'cc-exp-month': 'cc-exp-month', 'cc-exp-year': 'cc-exp-year', 'cc-csc': 'cc-csc', 'cc-type': 'cc-type'
  };
  function applyAutocomplete(f) {
    if (!f.ac || f.ac === 'off' || f.ac === 'on') return;
    var tokens = f.ac.split(' '), section = '';
    for (var i = 0; i < tokens.length; i++) {
      var tk = tokens[i];
      if (tk.indexOf('section-') === 0) section = tk.slice(8);
      else if (tk === 'shipping' || tk === 'billing') section = section ? section + ' ' + tk : tk;
      else if (tk === 'webauthn' && !f.type) f.type = 'username';
      else if (AC_TYPES[tk]) { f.type = AC_TYPES[tk]; f.html = true; }
    }
    if (f.type) f.section = section;
  }

  // --- Chromium's parser passes (form_field_parser.cc ParseFormFields), each a scanner over untyped fields ------------
  function Scanner(fields) { this.f = fields; this.i = 0; }
  Scanner.prototype.end = function () { return this.i >= this.f.length; };
  Scanner.prototype.cur = function () { return this.f[this.i]; };
  Scanner.prototype.peek = function (k) { return this.f[this.i + (k || 0)]; };
  function pass(fields, parse) {
    var open = fields.filter(function (f) { return !f.type; });
    var s = new Scanner(open);
    while (!s.end()) {
      var start = s.i, found = parse(s);
      if (!found) { s.i = start + 1; continue; }
      found.forEach(function (pair) { if (!pair[0].type) pair[0].type = pair[1]; });
      if (s.i === start) s.i++;
    }
  }
  function take(s, group, type, out, test) {
    var f = s.cur();
    if (!f || !is(f, group) || (test && !test(f))) return false;
    out.push([f, type]); s.i++; return true;
  }
  var textish = function (f) { return f.ctrl !== CTRL.select; };

  // email_field_parser.cc
  function parseEmail(s) {
    var out = [], f = s.cur();
    // Dew addition: an <input type=email> is an email box whatever its label says.
    if (f.ctrl === CTRL.email) { s.i++; return [[f, 'email']]; }
    return take(s, 'EMAIL_ADDRESS', 'email', out, function (g) { return g.ctrl === CTRL.text; }) ? out : null;
  }
  // phone_field_parser.cc, simplified to its common grammars: [country code] number [extension];
  // area code + number; area code + prefix + suffix.
  function takeUnlabeled(s, type, out) { var f = s.cur(); if (!f || f.label || f.ctrl === CTRL.select) return false; out.push([f, type]); s.i++; return true; }
  function parsePhone(s) {
    var out = [], start = s.i;
    if (take(s, 'PHONE_COUNTRY_CODE', 'tel-country-code', out) || take(s, 'AUGMENTED_PHONE_COUNTRY_CODE', 'tel-country-code', out)) {
      if (!(take(s, 'PHONE', 'tel-national', out, textish) || takeUnlabeled(s, 'tel-national', out))) { s.i = start; return null; }
    } else if (take(s, 'PHONE_AREA_CODE', 'tel-area-code', out)) {
      if (take(s, 'PHONE_PREFIX', 'tel-local-prefix', out) || takeUnlabeled(s, 'tel-local-prefix', out)) {
        if (!(take(s, 'PHONE_SUFFIX', 'tel-local-suffix', out) || takeUnlabeled(s, 'tel-local-suffix', out))) out[1][1] = 'tel-local';
      } else if (!(take(s, 'PHONE', 'tel-local', out, textish))) { s.i = start; return null; }
    } else if (!take(s, 'PHONE', 'tel', out, textish)) {
      return null;
    }
    take(s, 'PHONE_EXTENSION', 'tel-extension', out);
    return out;
  }

  // address_field_parser.cc (the non-"NG" parser): one address run, each kind of field at most once.
  function parseAddress(s) {
    var out = [], have = {}, first = s.cur();
    function once(group, type, test) {
      if (have[type]) return false;
      if (take(s, group, type, out, test)) { have[type] = 1; return true; }
      return false;
    }
    function ignore(group) { var f = s.cur(); if (f && is(f, group)) { s.i++; return true; } return false; }
    while (!s.end()) {
      var f = s.cur();
      if (ignore('ADDRESS_LOOKUP') || ignore('ADDRESS_NAME_IGNORED')) continue;
      // House number + street name (+ apartment), in any order (ParseAddressFieldSequence), only as a pair.
      if (!have['street-name'] && !have['address-line1']) {
        var a = s.peek(0), b = s.peek(1);
        if (a && b && ((is(a, 'ADDRESS_HOME_STREET_NAME') && is(b, 'ADDRESS_HOME_HOUSE_NUMBER')) ||
                       (is(a, 'ADDRESS_HOME_HOUSE_NUMBER') && is(b, 'ADDRESS_HOME_STREET_NAME')))) {
          var aStreet = is(a, 'ADDRESS_HOME_STREET_NAME') && is(b, 'ADDRESS_HOME_HOUSE_NUMBER');
          out.push([a, aStreet ? 'street-name' : 'house-number'], [b, aStreet ? 'house-number' : 'street-name']);
          have['street-name'] = have['house-number'] = 1; s.i += 2;
          once('ADDRESS_HOME_APT_NUM', 'apartment');
          continue;
        }
      }
      // ParseAddressLines: line 1 (a <textarea> is the whole street address), then line 2, then extras.
      if (!have['address-line1'] && !have['street-address'] && !have['street-name']) {
        if (f.ctrl === CTRL.textarea ? once('ADDRESS_LINE_1', 'street-address') : once('ADDRESS_LINE_1', 'address-line1')) {
          if (have['address-line1'] && once('ADDRESS_LINE_2', 'address-line2')) {
            once('ADDRESS_LINE_EXTRA', 'address-line3') || once('ADDRESS_LINE_2', 'address-line3');
          }
          continue;
        }
      }
      if ((have['address-line1'] || have['street-name']) && !have['address-line2'] && once('ADDRESS_LINE_2', 'address-line2')) continue;
      // ParseAddressField: dependent locality, city, state, country, landmark, zip — Chromium's order.
      // (Chromium tries dependent locality first; a field that also reads as a city is the city here. Its India-only
      // patterns, IN_*, aren't used.)
      if ((!is(f, 'CITY') && once('ADDRESS_HOME_DEPENDENT_LOCALITY', 'address-level3')) || once('CITY', 'address-level2') || once('STATE', 'address-level1') || once('COUNTRY', 'country') ||
          once('LANDMARK', 'landmark') || once('ZIP_CODE', 'postal-code') || once('ADDRESS_HOME_APT_NUM', 'apartment') ||
          once('OVERFLOW', 'address-line2') || once('COMPANY_NAME', 'organization')) continue;
      if (have['postal-code'] && ignore('ZIP_4')) continue;
      if (ignore('ATTENTION_IGNORED') || ignore('REGION_IGNORED')) continue;
      break;
    }
    if (!out.length) { return null; }
    return out;
  }

  // credit_card_field_parser.cc CreditCardFieldParser::Parse.
  function monthSelect(f) {
    if (!f || f.ctrl !== CTRL.select || f.options.length < 12 || f.options.length > 13) return false;
    var last = f.options[f.options.length - 1];
    return /12/.test(last.v) || /12/.test(last.t) ? !f.options.some(function (o) { return /[1-9][0-9]{3}/.test(o.v) || /[1-9][0-9]{3}/.test(o.t); }) : false;
  }
  function yearSelect(f) {
    if (!f || f.ctrl !== CTRL.select || is(f, 'DAY')) return false;
    if (f.options.some(function (o) { return /\b[1-9]\b/.test(o.t) || /(1999|99)/.test(o.t); })) return false;
    var y = new Date().getFullYear(), hits = 0;
    for (var k = 0; k < 3; k++) {
      var four = String(y + k), two = four.slice(2);
      if (f.options.some(function (o) { return o.v === four || o.t === four || o.v === two || o.t === two; })) hits++;
    }
    return hits === 3;
  }
  function cardTypeSelect(f) {
    if (!f || f.ctrl !== CTRL.select) return false;
    var brands = 0;
    f.options.forEach(function (o) { if (/visa|master.?card|american express|amex|discover/.test(o.t + ' ' + o.v)) brands++; });
    return brands >= 2;
  }
  function yearFormat(f) {
    if (f.ctrl === CTRL.select) return f.options.some(function (o) { return /^\d{4}$/.test(o.v); }) ? 'YYYY' : 'YY';
    if (f.maxLength === 2 || /\byy\b|^aa$/.test(f.placeholder) || /\byy\b(?!y)/.test(f.label)) return 'YY';
    return 'YYYY';
  }
  function dateFormat(f) {
    var hint = f.placeholder || f.label, sep = '/';
    var m = /mm\s*([-/.]?)\s*(yyyy|yy|aaaa|aa|jjjj|jj)/.exec(hint);
    if (m) { sep = m[1]; return 'MM' + sep + (m[2].length === 4 ? 'YYYY' : 'YY'); }
    if (/mm\s*\/\s*yy/.test(f.placeholder)) return 'MM/YY';
    if (f.maxLength === 4) return 'MMYY';
    if (f.maxLength && f.maxLength <= 5) return 'MM/YY';
    return /yyyy/.test(hint) ? 'MM/YYYY' : 'MM/YY';
  }
  function parseCard(s, inSubframe) {
    var start = s.i, out = [], holder = null, holderLow = false, last = null, type = null, csc = null, numbers = [],
        month = null, year = null, date = null, unknown = 0;
    for (var fields = 0; !s.end(); fields++) {
      var f = s.cur();
      if (is(f, 'GIFT_CARD') || is(f, 'DEBIT_GIFT_CARD')) break;
      if (!holder) {
        if (is(f, 'NAME_ON_CARD')) { holder = f; s.i++; continue; }
        if (fields > 0 && !month && !date && is(f, 'NAME_ON_CARD_CONTEXTUAL') && !is(f, 'CREDIT_CARD_NUMBER')) { holder = f; holderLow = true; s.i++; continue; }
      } else if (!last && !month && !date && is(f, 'LAST_NAME')) { last = f; s.i++; continue; }
      if (!type && cardTypeSelect(f)) { type = f; s.i++; unknown = 0; continue; }
      if (!csc && is(f, 'CREDIT_CARD_VERIFICATION_CODE')) {
        if (!numbers.length && !month && !date && !holder && s.i > 0 && !inSubframe) {
          // A security code is rarely the first field of a card (Chromium restores and goes on).
        } else { csc = f; s.i++; unknown = 0; continue; }
      }
      if (is(f, 'CREDIT_CARD_NUMBER')) { numbers.push(f); s.i++; unknown = 0; continue; }
      if (!month && !date) {
        if (f.el.getAttribute('type') === 'month') { date = f; date.format = 'YYYY-MM'; s.i++; unknown = 0; continue; }
        var n1 = s.peek(1);
        if (monthSelect(f) && yearSelect(n1)) { month = f; year = n1; s.i += 2; unknown = 0; continue; }
        if (yearSelect(f) && monthSelect(n1)) { year = f; month = n1; s.i += 2; unknown = 0; continue; }
        if ((is(f, 'CREDIT_CARD_EXP_MONTH') && n1 && is(n1, 'CREDIT_CARD_EXP_YEAR')) ||
            (is(f, 'CREDIT_CARD_EXP_MONTH_BEFORE_YEAR') && n1 && is(n1, 'CREDIT_CARD_EXP_YEAR_AFTER_MONTH'))) {
          month = f; year = n1; s.i += 2; unknown = 0; continue;
        }
        if ((!f.maxLength || f.maxLength >= 4) &&
            (is(f, 'CREDIT_CARD_EXP_DATE_2_DIGIT_YEAR') || is(f, 'CREDIT_CARD_EXP_DATE') || is(f, 'CREDIT_CARD_EXP_DATE_4_DIGIT_YEAR'))) {
          date = f; s.i++; unknown = 0; continue;
        }
      }
      unknown++;
      var any = csc || numbers.length || month || date;
      if (any && !(csc && numbers.length && (month || date)) && unknown < 4) { s.i++; fields--; continue; }
      break;
    }
    var hasExp = !!(month || date);
    var ok = (holder && (!holderLow || (numbers.length && (csc || hasExp)))) || ((csc || numbers.length) && hasExp) ||
             // Dew: a payment provider's iframe often holds one or two card fields alone (Chromium merges frames).
             (inSubframe && (numbers.length || csc || hasExp));
    if (!ok) { s.i = start; return null; }
    if (holder) out.push([holder, last ? 'cc-given-name' : 'cc-name']);
    if (last) out.push([last, 'cc-family-name']);
    if (type) out.push([type, 'cc-type']);
    numbers.forEach(function (n) { out.push([n, 'cc-number']); });
    if (csc) out.push([csc, 'cc-csc']);
    if (month) { out.push([month, 'cc-exp-month'], [year, 'cc-exp-year']); year.format = yearFormat(year); month.format = 'MM'; }
    if (date) { out.push([date, 'cc-exp']); if (!date.format) date.format = dateFormat(date); }
    return out;
  }
  // name_field_parser.cc: a full name, or first [middle] last (either order), honorifics and Spanish two surnames.
  function parseName(s) {
    var out = [], start = s.i;
    take(s, 'HONORIFIC_PREFIX', 'honorific-prefix', out);
    var f = s.cur();
    if (!f) { s.i = start; return null; }
    if (is(f, 'NAME_IGNORED') && !is(f, 'FULL_NAME')) { s.i = start; return null; }
    if (is(f, 'FIRST_NAME') && !is(f, 'FULL_NAME')) {
      out.push([f, 'given-name']); s.i++;
      take(s, 'MIDDLE_INITIAL', 'additional-name', out) || take(s, 'MIDDLE_NAME', 'additional-name', out);
      if (!take(s, 'LAST_NAME_FIRST', 'family-name', out)) take(s, 'LAST_NAME', 'family-name', out);
      else take(s, 'LAST_NAME_SECOND', 'family-name', out);
      return out;
    }
    if (is(f, 'LAST_NAME') || is(f, 'LAST_NAME_FIRST')) {
      var n = s.peek(1);
      if (n && is(n, 'FIRST_NAME')) { out.push([f, 'family-name'], [n, 'given-name']); s.i += 2; return out; }
      if (is(f, 'LAST_NAME_FIRST')) { out.push([f, 'family-name']); s.i++; take(s, 'LAST_NAME_SECOND', 'family-name', out); return out; }
      out.push([f, 'family-name']); s.i++; return out;
    }
    if (is(f, 'FULL_NAME') || (is(f, 'NAME_GENERIC') && textish(f))) { out.push([f, 'name']); s.i++; return out; }
    if (out.length) return out;
    s.i = start; return null;
  }
  function parseAlternativeName(s) {
    var out = [];
    if (take(s, 'ALT_FAMILY', 'family-name-phonetic', out) || take(s, 'ALTERNATIVE_FAMILY_NAME', 'family-name-phonetic', out)) {
      take(s, 'ALT_GIVEN', 'given-name-phonetic', out) || take(s, 'ALTERNATIVE_GIVEN_NAME', 'given-name-phonetic', out);
      return out;
    }
    if (take(s, 'ALT_GIVEN', 'given-name-phonetic', out) || take(s, 'ALTERNATIVE_GIVEN_NAME', 'given-name-phonetic', out)) {
      take(s, 'ALT_FAMILY', 'family-name-phonetic', out) || take(s, 'ALTERNATIVE_FAMILY_NAME', 'family-name-phonetic', out);
      return out;
    }
    return null;
  }
  function parseSearch(s) {
    var f = s.cur();
    if (f.ctrl === CTRL.search || (f.el.closest && f.el.closest('[role=search]'))) { s.i++; return [[f, 'search']]; }
    var out = [];
    return take(s, 'SEARCH_TERM', 'search', out) ? out : null;
  }
  function parseOneTimeCode(s) {
    var f = s.cur(), out = [];
    if (f.ctrl === CTRL.password || f.ctrl === CTRL.select) return null;
    var numeric = /numeric|decimal/.test(asciiLower(f.el.getAttribute('inputmode') || '')) || f.ctrl === CTRL.number || f.ctrl === CTRL.tel;
    var shortField = f.maxLength > 0 && f.maxLength <= 10;
    if (!is(f, 'OTP') && !is(f, 'ONE_TIME_CODE')) return null;
    // A bare "code" needs the shape of a code box: numeric or short.
    if (!/otp|one.?time|verif|2fa|mfa|totp|digit|sms|auth|確認|認証|验证|인증/.test(f.label + ' ' + f.name) && !(numeric || shortField)) return null;
    out.push([f, 'one-time-code']); s.i++; return out;
  }

  var FILLABLE_GROUPS = { contact: 1, address: 1, card: 1 };
  var GROUP_OF = {};
  [['login', 'username current-password new-password confirm-password'], ['one-time-code', 'one-time-code'],
   ['contact', 'name honorific-prefix given-name additional-name family-name given-name-phonetic family-name-phonetic email tel tel-country-code tel-national tel-area-code tel-local tel-local-prefix tel-local-suffix tel-extension'],
   ['address', 'organization street-address address-line1 address-line2 address-line3 street-name house-number apartment address-level1 address-level2 address-level3 postal-code country landmark'],
   ['card', 'cc-name cc-given-name cc-family-name cc-number cc-exp cc-exp-month cc-exp-year cc-csc cc-type'], ['search', 'search']]
    .forEach(function (g) { g[1].split(' ').forEach(function (t) { GROUP_OF[t] = g[0]; }); });

  function classifyAutofill(fields, inSubframe) {
    // Password-type fields stay in: only card patterns accept them (a security code or card number in a password box).
    var heuristic = fields.filter(function (f) { return !f.type; });
    pass(heuristic, parseEmail);
    pass(heuristic, parsePhone);
    pass(heuristic, parseAddress);
    pass(heuristic, function (s) { return parseCard(s, inSubframe); });
    pass(heuristic, parseName);
    pass(heuristic, parseAlternativeName);
    pass(heuristic, parseSearch);
    pass(heuristic, parseOneTimeCode);
    // ClearCandidatesIfHeuristicsDidNotFindEnoughFields: fewer than 3 distinct fillable types found by heuristics →
    // drop them, except single fields Chromium allows alone (email, one-time code) and, for Dew, card fields in a
    // sub-frame. Types from autocomplete attributes always stay.
    var distinct = {};
    heuristic.forEach(function (f) { if (f.type && FILLABLE_GROUPS[GROUP_OF[f.type]]) distinct[f.type] = 1; });
    if (Object.keys(distinct).length < 3) {
      heuristic.forEach(function (f) {
        if (!f.type || !FILLABLE_GROUPS[GROUP_OF[f.type]] || f.type === 'email') return;
        if (inSubframe && GROUP_OF[f.type] === 'card' && f.type !== 'cc-name') return;
        f.type = null; f.format = '';
      });
    }
  }

  // --- Login fields --------------------------------------------------------------------------------------------------
  function loginText(f) { return f.label + ' ' + f.name + ' ' + f.placeholder + ' ' + asciiLower(f.el.id || ''); }
  // The text around a form that tells what it is: its buttons, headings, action and name, and the fields' labels. A
  // form-less group reads the buttons near its fields (up to three ancestors).
  function formText(form, fields) {
    var t = '', roots = [];
    if (form && form.nodeType === 1) roots.push(form);
    else fields.forEach(function (f) {
      var n = f.el;
      for (var k = 0; k < 3 && n.parentElement; k++) n = n.parentElement;
      if (roots.indexOf(n) < 0) roots.push(n);
    });
    for (var ri = 0; ri < roots.length && ri < 4; ri++) {
      var r = roots[ri];
      var buttons = r.querySelectorAll('button,input[type=submit],input[type=button],[role=button],h1,h2,h3,legend');
      for (var i = 0; i < buttons.length && i < 20; i++) t += ' ' + (buttons[i].value || buttons[i].textContent || '');
      var links = r.querySelectorAll('a');
      for (var k = 0; k < links.length && k < 30; k++) { var lt = links[k].textContent || ''; if (LOGIN.forgot.test(lt)) t += ' ' + lt; }
      if (r.tagName === 'FORM') t += ' ' + (r.getAttribute('action') || '') + ' ' + (r.id || '') + ' ' + (r.getAttribute('name') || '') + ' ' + (r.className || '');
    }
    fields.forEach(function (f) { t += ' ' + f.label + ' ' + f.placeholder; });
    return clean(t);
  }
  // Username words win over Chromium's name patterns, which match "Nom d'utilisateur", "Nombre de usuario", "ユーザー名".
  function saysUsername(f) { var t = loginText(f); return LOGIN.strongUser.test(t) && !LOGIN.personName.test(t); }
  function isNameLike(f) {
    return !saysUsername(f) && (is(f, 'FULL_NAME') || is(f, 'FIRST_NAME') || is(f, 'LAST_NAME') || /^(name|full.?name|your.?name)$/.test(f.label));
  }
  function textLike(f) { return f && (f.ctrl === CTRL.text || f.ctrl === CTRL.email || f.ctrl === CTRL.tel || f.ctrl === CTRL.number); }
  function usernameCandidate(f) {
    return textLike(f) && f.type !== 'search' && f.type !== 'one-time-code' && GROUP_OF[f.type] !== 'card' && GROUP_OF[f.type] !== 'address' &&
      !(f.type && f.type !== 'email' && f.type !== 'tel' && f.type !== 'username' && !(GROUP_OF[f.type] === 'contact' && saysUsername(f))) &&
      !isNameLike(f);
  }
  function classifyLogin(form, fields, pageHasLogin) {
    var passwords = fields.filter(function (f) { return f.ctrl === CTRL.password && f.visible && !f.type; });
    var htmlPasswords = fields.filter(function (f) { return f.ctrl === CTRL.password && f.html && GROUP_OF[f.type] === 'login'; });
    var text = formText(form, fields);
    var signupWords = LOGIN.signup.test(text), nameField = fields.some(function (f) { return f.visible && isNameLike(f); });
    var signup = signupWords || nameField;
    // 1. Roles from labels.
    passwords.forEach(function (f) {
      var t = loginText(f);
      if (LOGIN.confirm.test(t)) f.type = 'confirm-password';
      else if (LOGIN.current.test(t)) f.type = 'current-password';
      else if (LOGIN.fresh.test(t)) f.type = 'new-password';
    });
    // 2. Roles from how many password fields there are (form_data_parser.cc's fallback, without the server).
    var open = passwords.filter(function (f) { return !f.type; });
    var known = function (type) { return passwords.some(function (f) { return f.type === type; }); };
    // A lone password is a new one only on strong evidence (its own label, autocomplete, or sign-up words with a name
    // field or without login words): a login read as a sign-up would get no list and no fill, while a sign-up read as
    // a login still saves its password.
    if (passwords.length === 1 && open.length === 1) {
      open[0].type = !known('current-password') && signupWords && (nameField || !(LOGIN.signin.test(text) || LOGIN.forgot.test(text))) ? 'new-password' : 'current-password';
    }
    else if (passwords.length === 2) {
      if (open.length === 2) { open[0].type = known('current-password') ? 'new-password' : (signup || !LOGIN.current.test(text) ? 'new-password' : 'current-password'); open[1].type = open[0].type === 'new-password' ? 'confirm-password' : 'new-password'; }
      else if (open.length === 1) open[0].type = known('current-password') ? 'new-password' : known('new-password') ? (passwords.indexOf(open[0]) === 0 ? 'current-password' : 'confirm-password') : 'new-password';
    } else if (passwords.length >= 3) {
      var order = ['current-password', 'new-password', 'confirm-password'];
      open.forEach(function (f) { var i = Math.min(passwords.indexOf(f), 2); f.type = known(order[i]) ? 'new-password' : order[i]; });
    }
    // 3. The username: an autocomplete=username field (even hidden: a two-step login's second step), else the nearest
    // text field before the first password, preferring one that looks like a username; never a name, address or code.
    var all = passwords.concat(htmlPasswords);
    var firstPass = all.length ? all.reduce(function (a, b) { return fields.indexOf(a) < fields.indexOf(b) ? a : b; }) : null;
    var tagged = fields.filter(function (f) { return f.type === 'username'; });
    if (firstPass) {
      if (!tagged.length) {
        var passIdx = -1;
        for (var pi = 0; pi < fields.length; pi++) { if (fields[pi] === firstPass) { passIdx = pi; break; } }
        var before = [];
        for (var bi = 0; bi < passIdx; bi++) { if (fields[bi].visible && usernameCandidate(fields[bi])) before[before.length] = fields[bi]; }
        var pick = null;
        for (var j = before.length - 1; j >= 0 && !pick; j--) if (LOGIN.user.test(loginText(before[j])) || before[j].ctrl === CTRL.email || before[j].type === 'email') pick = before[j];
        if (!pick && before.length) pick = before[before.length - 1];
        // Nothing qualified: the nearest text field before the password, as Dew's old script did, unless it's a card,
        // address, search or code field.
        if (!pick) {
          for (var ni = passIdx - 1; ni >= 0; ni--) {
            var nf = fields[ni];
            if (nf.visible && textLike(nf) && nf.type !== 'search' && nf.type !== 'one-time-code' && GROUP_OF[nf.type] !== 'card' && GROUP_OF[nf.type] !== 'address') {
              pick = nf;
              break;
            }
          }
        }
        if (pick) pick.type = 'username';
      }
      return true;
    }
    if (tagged.length) return true;
    // 4. No password: the first step of a two-step login — one visible text field that looks like a username, in a
    // form that isn't a newsletter, a search or a message form, with a Next / Sign in button or a login-named field,
    // on a page with no other login form.
    if (fields.some(function (f) { return f.visible && f.ctrl === CTRL.textarea; })) return false;
    var visibleText = fields.filter(function (f) { return f.visible && f.ctrl !== CTRL.select && f.type !== 'search'; });
    if (visibleText.length !== 1) return false;
    var u = visibleText[0], ut = loginText(u);
    if (!usernameCandidate(u) || LOGIN.newsletter.test(text)) return false;
    if (!(LOGIN.user.test(ut) || u.ctrl === CTRL.email || u.type === 'email')) return false;
    if (!(LOGIN.step.test(text) || LOGIN.strongUser.test(ut))) return false;
    if (typeof pageHasLogin === 'function' ? pageHasLogin() : pageHasLogin) return false;
    u.type = 'username';
    return true;
  }

  // --- Forms ---------------------------------------------------------------------------------------------------------
  var inSubframe = (function () { try { return window.top !== window; } catch (e) { return true; } })();
  var uncall = Function.prototype.bind.bind(Function.prototype.call);
  var formElementsGetter = (function () {
    try {
      var d = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'elements');
      return d && d.get ? uncall(d.get) : null;
    } catch (e) { return null; }
  })();
  function formsOf(doc) {
    var groups = [], byForm = new Map(), formless = [];
    var controls = doc.querySelectorAll('input,select,textarea');
    for (var i = 0; i < controls.length; i++) {
      var el = controls[i];
      if (!controlOf(el)) continue;
      var form = el.form || null;
      if (form) { if (!byForm.has(form)) { byForm.set(form, []); groups.push({ form: form, els: byForm.get(form) }); } byForm.get(form).push(el); }
      else formless.push(el);
    }
    if (formless.length) groups.push({ form: null, els: formless });
    return groups;
  }
  function classifyGroup(group, pageHasLogin) {
    var fields = [];
    for (var gi = 0; gi < group.els.length && gi < MAX_FIELDS; gi++) {
      var d = describe(group.els[gi]);
      if (d) fields[fields.length] = d;
    }
    fields.forEach(applyAutocomplete);
    classifyAutofill(fields, inSubframe);
    classifyLogin(group.form, fields, pageHasLogin);
    // Sections: autocomplete's, else a new one when an address / contact type repeats (Chromium's sectioning, simplified).
    var section = 1, seen = {};
    fields.forEach(function (f) {
      if (!f.type) return;
      var g = GROUP_OF[f.type];
      if (f.section) return;
      if (g === 'address' || g === 'contact') {
        // Dew: a label or name that says billing / shipping names the section (Chromium only reads autocomplete).
        var hint = /bill/.test(f.label + ' ' + f.name) ? 'billing' : /ship|deliver/.test(f.label + ' ' + f.name) ? 'shipping' : '';
        if (hint) { f.section = hint; return; }
        if (seen[f.type]) { section++; seen = {}; }
        seen[f.type] = 1;
        f.section = String(section);
      }
    });
    return fields.filter(function (f) { return !!f.type; });
  }
  function hasPasswordLogin(groups) {
    return groups.some(function (g) {
      return g.els.some(function (el) { return controlOf(el) === CTRL.password && visible(el); });
    });
  }
  function hasVisiblePassword(scope) {
    if (!scope || !scope.querySelectorAll) return false;
    var passes = scope.querySelectorAll('input[type="password" i]');
    for (var i = 0; i < passes.length; i++) if (visible(passes[i])) return true;
    return false;
  }
  function result(f) { return { element: f.el, type: f.type, group: GROUP_OF[f.type], section: f.section, format: f.format }; }
  function scopeFor(el) {
    var doc = (el && el.ownerDocument) || document;
    var root = el && el.getRootNode ? el.getRootNode() : doc;
    return root && typeof root.querySelectorAll === 'function' ? root : doc;
  }
  function groupFor(el) {
    var scope = scopeFor(el), groups = formsOf(scope);
    for (var i = 0; i < groups.length; i++) if (groups[i].els.indexOf(el) >= 0) return { group: groups[i], all: groups };
    return null;
  }
  function formFields(el) {
    if (!el || el.nodeType !== 1 || !controlOf(el)) return [];
    var doc = el.ownerDocument || document;
    var root = el.getRootNode ? el.getRootNode() : doc;
    var scope = root && typeof root.querySelectorAll === 'function' ? root : doc;
    var inTree = root === doc || (root && root.nodeType === 11 && el.isConnected !== false);
    var form = el.form || null;
    if (inTree && form && formElementsGetter) {
      var raw = null;
      try { raw = formElementsGetter(form); } catch (e) {}
      if (raw) {
        var els = [], ownPass = false, inEls = false;
        for (var i = 0; i < raw.length; i++) {
          var r = raw[i], rc = controlOf(r);
          if (!rc) continue;
          els.push(r);
          if (r === el) inEls = true;
          if (rc === CTRL.password) ownPass = true;
        }
        if (inEls) {
          return classifyGroup({ form: form, els: els }, function () {
            return !ownPass && (hasVisiblePassword(scope) || (scope !== doc && hasVisiblePassword(doc)));
          }).map(result);
        }
      }
    } else if (inTree && !form) {
      var controls = scope.querySelectorAll('input,select,textarea'), formless = [], otherPasses = [], ownPass2 = false, inFormless = false;
      for (var j = 0; j < controls.length; j++) {
        var c = controls[j], cc = controlOf(c);
        if (!cc) continue;
        if (!c.form) {
          formless.push(c);
          if (c === el) inFormless = true;
          if (cc === CTRL.password) ownPass2 = true;
        } else if (cc === CTRL.password) {
          otherPasses.push(c);
        }
      }
      if (!inFormless) return [];
      return classifyGroup({ form: null, els: formless }, function () {
        return !ownPass2 && (otherPasses.some(visible) || (scope !== doc && hasVisiblePassword(doc)));
      }).map(result);
    }
    var found = groupFor(el);
    if (!found) return [];
    var pageHasLogin = !found.group.els.some(function (e) { return controlOf(e) === CTRL.password; }) &&
      (hasPasswordLogin(found.all) || (scope !== doc && hasVisiblePassword(doc)));
    return classifyGroup(found.group, pageHasLogin).map(result);
  }
  function field(el) {
    var list = formFields(el);
    for (var i = 0; i < list.length; i++) if (list[i].element === el) {
      var r = list[i]; return { type: r.type, group: r.group, section: r.section, format: r.format };
    }
    return null;
  }
  function classify(root) {
    var scope = root && (root.nodeType === 9 || root.nodeType === 11) ? root
      : (root && root.getRootNode ? root.getRootNode() : (root && root.ownerDocument)) || document;
    if (!scope || typeof scope.querySelectorAll !== 'function') scope = (root && root.ownerDocument) || document;
    var groups = formsOf(scope), loginPage = hasPasswordLogin(groups), out = [];
    groups.forEach(function (g) {
      var own = g.els.some(function (e) { return controlOf(e) === CTRL.password; });
      classifyGroup(g, loginPage && !own).forEach(function (f) {
        if (!root || root.nodeType === 9 || root.nodeType === 11 || root === f.el || (root.contains && root.contains(f.el))) out.push(result(f));
      });
    });
    return out;
  }

  // --- The shared field watch (see FieldDetector.swift's comment) ---------------------------------------------------
  // The natives are taken now, before any page script runs, and bound so a page replacing `Function.prototype.call`
  // later changes nothing: observeNative(observer, target, options), setTimer(window, fn, ms)…
  var NativeObserver = window.MutationObserver;
  var setTimer = uncall(window.setTimeout), clearTimer = uncall(window.clearTimeout);
  var observeNative = NativeObserver && uncall(NativeObserver.prototype.observe);
  var disconnectNative = NativeObserver && uncall(NativeObserver.prototype.disconnect);
  var takeRecordsNative = NativeObserver && uncall(NativeObserver.prototype.takeRecords);
  var addDocListener = window.EventTarget && uncall(window.EventTarget.prototype.addEventListener);
  var removeDocListener = window.EventTarget && uncall(window.EventTarget.prototype.removeEventListener);
  var COOL_MS = 100, WATCH_OPTIONS = { childList: true, subtree: true };
  var subscribers = [], observer = null, observedRoot = null, attached = false, cooling = null, starting = false;
  // Patch 0026 (the native form signal): the engine says so before any page script runs. Then the engine calls
  // engineWake() when a form, input or select is added, moved, re-associated or taken away, and the page-wide observer
  // is attached only while a subscriber is eager. Without it, everything below runs as design B.
  var NATIVE = false;
  try { NATIVE = !!(window.dew && window.dew.nativeFormSignal === 1); } catch (e) {}
  var ENGINE = 'engine', engineWakes = typeof window.__dewFieldsPendingWakes === 'number' ? window.__dewFieldsPendingWakes : 0, nativeStarted = false;
  function anyEager() {
    for (var i = 0; i < subscribers.length; i++) {
      try { if (subscribers[i].eager && subscribers[i].eager()) return true; } catch (e) {}
    }
    return false;
  }
  function tickAll(records) {
    for (var i = 0; i < subscribers.length; i++) { try { subscribers[i].tick(records); } catch (e) {} }
  }
  function attach() {
    if (!observer && NativeObserver) {
      try { observer = new NativeObserver(changed); } catch (e) {} // built when first needed: an idle frame has none
    }
    if (attached && observedRoot !== document) detach();
    if (attached || !observer || !document) return;
    try { observeNative(observer, document, WATCH_OPTIONS); observedRoot = document; attached = true; } catch (e) {}
  }
  function lookAgain() {
    if (cooling !== null) { clearTimer(window, cooling); cooling = null; }
    tickAll(null);
    attach();
  }
  function detach() {
    if (!attached) return;
    try { disconnectNative(observer); } catch (e) {}
    observedRoot = null;
    attached = false;
  }
  // Native path: the observer is attached while a subscriber is eager, and not otherwise (no rest timer: the engine's
  // wakes stand in for the look after it).
  function settle() {
    if (anyEager()) attach(); else detach();
  }
  // A tick with the engine's marker, standing for "a form, input or select changed" (not a record list, not the
  // rest's null). Also while the observer is attached: it may have been attached after the change the wake is for (a
  // field focused in the same task as card fields added), and then has no record of it.
  function wakeAll() {
    tickAll(ENGINE);
    settle();
  }
  function engineWake() {
    if (!NATIVE) return;
    if (attached && observedRoot !== document) detach();
    if (!nativeStarted && document.readyState !== 'loading') nativeStarted = true;
    engineWakes++;
    wakeAll();
  }
  function onVisibilityChange() {
    if (cooling !== null && document.visibilityState === 'visible') lookAgain();
  }
  function addDocEvent(type, fn, opts) {
    if (addDocListener) { try { addDocListener(document, type, fn, opts); return; } catch (e) {} }
    document.addEventListener(type, fn, opts);
  }
  function removeDocEvent(type, fn, opts) {
    if (removeDocListener) { try { removeDocListener(document, type, fn, opts); return; } catch (e) {} }
    document.removeEventListener(type, fn, opts);
  }
  function changed(records) {
    tickAll(records);
    if (NATIVE) { settle(); return; }
    if (anyEager()) return;
    try { disconnectNative(observer); } catch (e) {}
    observedRoot = null;
    attached = false;
    cooling = setTimer(window, lookAgain, COOL_MS);
  }
  var streamGen = 0;
  function startWatch() {
    if (NATIVE) {
      if (nativeStarted) return;
      nativeStarted = true;
      var lateReason = typeof window.__dewFieldsLateReason === 'string' ? window.__dewFieldsLateReason : '';
      settle();
      // What the page's own DOMContentLoaded handlers draw: they run after this one, and Blink says nothing until
      // they're done (the coverage map's gap 3). When armed late by an engine wake or a focus/click on an unlatched
      // document after load, skip the extra wakeAll tick (subscribers already handle the in-flight event or sync scan,
      // and a click must not trigger a spurious document-wide card-frame scan under 0026 v2/v3 narrow mode).
      if (lateReason !== 'engine' && lateReason !== 'focusin' && lateReason !== 'pointerdown' && lateReason !== 'keydown') {
        var gen = streamGen;
        setTimer(window, function () { if (gen === streamGen) wakeAll(); }, 0);
      }
      return;
    }
    if (!observer) {
      if (!NativeObserver) return;
      try { observer = new NativeObserver(changed); } catch (e) { return; }
    }
    attach();
  }
  function rebind() {
    streamGen++;
    detach();
    if (cooling !== null) { clearTimer(window, cooling); cooling = null; }
    if (!starting) return;
    addDocEvent('visibilitychange', onVisibilityChange);
    if (document.readyState === 'loading') {
      nativeStarted = false;
      var gen = streamGen, done = false;
      var onRS = function () {
        if (done || gen !== streamGen) { removeDocEvent('readystatechange', onRS); return; }
        if (document.readyState !== 'loading') onReady();
      };
      var onReady = function () {
        if (done || gen !== streamGen) return;
        done = true;
        removeDocEvent('readystatechange', onRS);
        startWatch();
      };
      addDocEvent('DOMContentLoaded', onReady, { once: true });
      addDocEvent('readystatechange', onRS);
      setTimer(window, function () {
        if (done || gen !== streamGen) return;
        if (document.readyState !== 'loading') { onReady(); return; }
        if (document.documentElement && !NATIVE && !attached) startWatch();
      }, 100);
    } else if (NATIVE) {
      nativeStarted = true;
      settle();
    } else {
      startWatch();
    }
  }
  function watch(subscriber) {
    if (subscriber && typeof subscriber.tick === 'function') subscribers.push(subscriber);
    if (!starting) {
      starting = true;
      // Added now, at document start, before a page script could replace addEventListener.
      addDocEvent('visibilitychange', onVisibilityChange);
      if (document.readyState === 'loading') addDocEvent('DOMContentLoaded', startWatch, { once: true });
      else startWatch();
    }
    return Object.freeze({
      // Called by a subscriber that may now need every change (its eager() may have turned true): while the watch is
      // letting go of the page, it looks again at once and holds on.
      // Native path: the observer is attached now if the subscriber turned eager (or let go if nothing is).
      wake: function () {
        if (NATIVE) { settle(); return; }
        if (anyEager()) {
          if (cooling !== null) lookAgain();
          else if (!attached) attach();
        }
      },
      // Synchronously drains queued MutationRecords (for same-task remove + reinsert + refocus detection).
      flush: function () {
        if (!attached || !observer || !takeRecordsNative) return;
        var recs = null;
        try { recs = takeRecordsNative(observer); } catch (e) { recs = null; }
        if (recs && recs.length) changed(recs);
      }
    });
  }
  // Calls `moved()` when `el` moves in the viewport or changes size, with no timer and no work while it stays put, as
  // Floating UI's `observeMove`: an IntersectionObserver whose root is the viewport shrunk to the element's rect, with
  // the threshold at how much of the element shows there, so a move changes that and calls back; it then looks again
  // from the new rect. A ResizeObserver sees a size change. `moved()` returning false stops it, as `stop()` does.
  // An element an ancestor clips away entirely shows 0, which no move changes: it is looked at once a second until it
  // shows. In a sub-frame the root is the frame's own viewport: the frame moving in its page isn't seen.
  function follow(el, moved) {
    var io = null, ro = null, wait = null, stopped = false;
    function stop() {
      stopped = true; clearTimeout(wait); wait = null;
      if (io) io.disconnect();
      if (ro) ro.disconnect();
      io = null; ro = null;
    }
    function tell() {
      if (!stopped && moved() === false) stop();
      return !stopped;
    }
    function same(a, b) {
      return Math.abs(a.left - b.left) < 1 && Math.abs(a.top - b.top) < 1 && Math.abs(a.width - b.width) < 1 && Math.abs(a.height - b.height) < 1;
    }
    function arm(threshold) {
      clearTimeout(wait); wait = null;
      if (io) io.disconnect();
      io = null;
      if (stopped || typeof IntersectionObserver !== 'function') return;
      // The viewport's size: in quirks mode (no doctype) the root element's is the whole page's, the body's is the window's.
      var r = el.getBoundingClientRect(), view = document.compatMode === 'BackCompat' && document.body ? document.body : document.documentElement;
      if (!r.width || !r.height) return;
      var margin = [r.top, view.clientWidth - r.right, view.clientHeight - r.bottom, r.left]
        .map(function (v) { return -Math.floor(v) + 'px'; }).join(' ');
      var first = true;
      function seen(entries) {
        var ratio = entries[entries.length - 1].intersectionRatio, wasFirst = first;
        first = false;
        if (ratio !== threshold) {
          if (!wasFirst) { if (tell()) arm(1); return; }
          // Clipped away entirely: nothing would call back, so look again in a second.
          if (!ratio) { if (io) io.disconnect(); io = null; wait = setTimeout(function () { if (tell()) arm(1e-7); }, 1000); return; }
          if (tell()) arm(ratio);
          return;
        }
        // An observer can report the whole element inside while it moved (seen under load): compare the rects.
        if (ratio === 1 && !same(r, el.getBoundingClientRect()) && tell()) arm(1);
      }
      var options = { root: document, rootMargin: margin, threshold: Math.max(0, Math.min(1, threshold)) || 1 };
      try { io = new IntersectionObserver(seen, options); } catch (e) { delete options.root; io = new IntersectionObserver(seen, options); }
      io.observe(el);
    }
    if (typeof ResizeObserver === 'function') {
      var sized = false;
      // Its first call is the size at observe, not a change.
      ro = new ResizeObserver(function () { if (!sized) { sized = true; return; } if (tell()) arm(1); });
      ro.observe(el);
    }
    arm(1);
    return { stop: stop };
  }
  // For tests and diagnostics: whether the native path is on, the engine's wakes so far, whether the page-wide observer
  // was ever built and whether it is attached now.
  function stats() { return { native: NATIVE, engineWakes: engineWakes, built: !!observer, observing: attached }; }

  var api = { version: 1, field: field, formFields: formFields, classify: classify, watch: watch,
              engineWake: engineWake, native: NATIVE, ENGINE: ENGINE, stats: stats, follow: follow };
  try {
    Object.freeze(api);
    Object.defineProperty(window, '__dewFields', {
      value: api,
      writable: false, enumerable: false, configurable: false
    });
  } catch (e) {}
  if (window.__dewFields !== api) return;
  return [api, rebind, engineWake];
})();

"""#
  // swiftlint:enable line_length
}
