import Foundation

/// What a page sees of the engine, for the page report's "What this page sees" (`summary`): the user agent and client
/// hints and whether they agree, `navigator.webdriver`, how many plugins, Dew-named globals, and which built-in functions
/// aren't native any more (a script replaced them: Dew's, an extension's, the page's own). Read once in the page's main
/// frame, where its own scripts run, through the DevTools protocol (`Runtime.evaluate`, no `Runtime.enable`); it reads,
/// never changes. Nothing of the page's content, storage or cookies is read.
public enum DeveloperFingerprint {
  /// The probe. Its value is an object; every part catches its own failure (as `{ "error": … }`).
  public static let script = #"""
  (async () => {
    const safe = async (f) => { try { return await f(); } catch (e) { return { error: String(e && e.message || e) }; } };
    const native = (f) => { try { return typeof f === 'function' && /\{\s*\[native code\]\s*\}\s*$/.test(Function.prototype.toString.call(f)); } catch (e) { return false; } };
    const out = {};
    out.userAgent = navigator.userAgent;
    out.platform = navigator.platform;
    out.webdriver = navigator.webdriver;
    out.clientHints = await safe(async () => {
      const d = navigator.userAgentData;
      if (!d) return null;
      const high = await d.getHighEntropyValues(['architecture', 'bitness', 'model', 'platformVersion', 'uaFullVersion', 'fullVersionList', 'wow64', 'formFactors']);
      return { brands: d.brands, mobile: d.mobile, platform: d.platform, high };
    });
    out.plugins = await safe(() => (navigator.plugins || []).length);
    // Built-in functions a script replaced (Dew's, an extension's, the page's own): each built-in interface's own methods
    // and accessors, plus a few globals, whose source no longer reads as native. Only built-in interfaces (a native
    // constructor, or one of the key ones by name in case its constructor itself was replaced): never the page's own
    // classes, whose names could tell the site.
    out.notNative = await safe(() => {
      const found = [];
      const key_interfaces = new Set(['Function', 'Object', 'Array', 'Promise', 'Proxy', 'Error', 'EventTarget', 'Node', 'Element',
        'HTMLElement', 'Document', 'Window', 'Navigator', 'XMLHttpRequest', 'WebSocket', 'Worker', 'AudioNode', 'AudioContext',
        'HTMLMediaElement', 'HTMLCanvasElement', 'CanvasRenderingContext2D', 'WebGLRenderingContext', 'PublicKeyCredential',
        'CredentialsContainer', 'MutationObserver', 'IntersectionObserver', 'Request', 'Response', 'Headers', 'URL']);
      const seen = new Set();
      const check = (name, f) => { if (typeof f === 'function' && !seen.has(f)) { seen.add(f); if (!native(f)) found.push(name); } };
      for (const g of ['fetch', 'setTimeout', 'setInterval', 'requestAnimationFrame', 'postMessage', 'addEventListener', 'open', 'alert']) check(g, window[g]);
      check('Function.prototype.toString', Function.prototype.toString);
      for (const key of Object.getOwnPropertyNames(window)) {
        if (!/^[A-Z]/.test(key)) continue;
        let C; try { C = window[key]; } catch (e) { continue; }
        if (typeof C !== 'function' || !C.prototype) continue;
        if (!native(C) && !key_interfaces.has(key)) continue;
        check(key, C);
        for (const target of [C.prototype, C]) {
          let names; try { names = Object.getOwnPropertyNames(target); } catch (e) { continue; }
          for (const name of names) {
            if (name === 'constructor' || name === 'prototype' || name === 'caller' || name === 'arguments' || name === 'length' || name === 'name') continue;
            const d = Object.getOwnPropertyDescriptor(target, name);
            if (!d) continue;
            const where = key + (target === C ? '.' : '.prototype.') + name;
            check(where, d.value);
            check(where + ' (get)', d.get);
            check(where + ' (set)', d.set);
          }
        }
        if (found.length >= 200) break;
      }
      return found;
    });
    // Globals the page has that a plain Chromium page doesn't start with, named like Dew's (window.dew, __dew…).
    out.dewGlobals = await safe(() => Object.getOwnPropertyNames(window).filter(k => /^(dew$|__dew)/i.test(k)));
    return out;
  })()
  """#

  /// The probe's answer as the bundle's lines, with what the engine says (its version, the native passkey gate).
  /// `isPrivate`: a private page's replaced functions are only counted.
  public static func summary(fromProbe raw: String?, engine: String, nativePasskeyGate: Bool, isPrivate: Bool = false) -> [String] {
    var lines = ["Engine: \(engine)", "Native passkey gate: \(nativePasskeyGate ? "on (Dew's, inside the engine, every page)" : "off")"]
    guard let raw, let o = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any], o["error"] == nil else {
      lines.append("The page couldn't be read\(raw.map { ": \($0.prefix(200))" } ?? ".")")
      return lines
    }
    let ua = o["userAgent"] as? String ?? ""
    lines.append("User agent: \(ua)")
    let hints = o["clientHints"] as? [String: Any]
    let brands = (hints?["brands"] as? [[String: Any]] ?? []).compactMap { b -> String? in
      guard let name = b["brand"] as? String, let version = b["version"] as? String else { return nil }
      return "\(name) \(version)"
    }
    let high = hints?["high"] as? [String: Any]
    if let hints {
      var line = "Client hints: \(brands.joined(separator: ", "))"
      if let platform = hints["platform"] as? String { line += " · \(platform)" + ((high?["platformVersion"] as? String).map { " \($0)" } ?? "") }
      if let arch = high?["architecture"] as? String { line += " · \(arch)" + ((high?["bitness"] as? String).map { " \($0)-bit" } ?? "") }
      if hints["mobile"] as? Bool == true { line += " · mobile" }
      lines.append(line)
      let mismatches = hintMismatches(userAgent: ua, brands: hints["brands"] as? [[String: Any]] ?? [], platform: hints["platform"] as? String,
                                      mobile: hints["mobile"] as? Bool ?? false)
      lines.append(mismatches.isEmpty ? "User agent and client hints: match" : "User agent and client hints: don't match (\(mismatches.joined(separator: "; ")))")
    } else {
      lines.append("Client hints: none (navigator.userAgentData is missing)")
    }
    lines.append("navigator.webdriver: \((o["webdriver"] as? Bool).map { $0 ? "true" : "false" } ?? "missing")")
    if let plugins = o["plugins"] as? Int { lines.append("Plugins: \(plugins)") }
    let dew = o["dewGlobals"] as? [String] ?? []
    lines.append("Dew globals: \(dew.isEmpty ? "none" : dew.joined(separator: ", "))")
    let notNative = o["notNative"] as? [String] ?? []
    let shown = notNative.prefix(40)
    if isPrivate {
      lines.append("Not native: \(notNative.count) (a private page: not named)")
    } else {
      lines.append("Not native (\(notNative.count)): \(notNative.isEmpty ? "none" : shown.joined(separator: ", ") + (notNative.count > shown.count ? ", and \(notNative.count - shown.count) more" : ""))")
    }
    return lines
  }

  /// Where the user agent and the client hints say different things: the Chromium (or Chrome) major version, the
  /// platform, mobile or not.
  static func hintMismatches(userAgent ua: String, brands: [[String: Any]], platform: String?, mobile: Bool) -> [String] {
    var out: [String] = []
    let uaMajor = ua.range(of: #"Chrome/(\d+)"#, options: .regularExpression).map { String(ua[$0].dropFirst("Chrome/".count)) }
    let hintMajor = brands.first { ["Chromium", "Google Chrome"].contains($0["brand"] as? String ?? "") }?["version"] as? String
    if let uaMajor, let hintMajor, uaMajor != hintMajor { out.append("Chrome \(uaMajor) in the user agent, \(hintMajor) in the hints") }
    if uaMajor == nil { out.append("no Chrome version in the user agent") }
    if hintMajor == nil { out.append("no Chromium brand in the hints") }
    let uaPlatform = ua.contains("Macintosh") ? "macOS" : ua.contains("Windows") ? "Windows" : ua.contains("Android") ? "Android"
      : ua.contains("iPhone") || ua.contains("iPad") ? "iOS" : ua.contains("Linux") ? "Linux" : nil
    if let uaPlatform, let platform, uaPlatform != platform { out.append("\(uaPlatform) in the user agent, \(platform) in the hints") }
    if ua.contains("Mobile") != mobile { out.append(mobile ? "mobile in the hints only" : "mobile in the user agent only") }
    return out
  }
}
