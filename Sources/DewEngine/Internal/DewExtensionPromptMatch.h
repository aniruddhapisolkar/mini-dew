// Who answers an extension prompt Chromium asks Dew (engine patch 0032), as pure decisions: which of Dew's own
// expectations a prompt fulfills, where an unexpected one goes, and whether a Web Store install call goes on to Chrome.
// CEF-free, for DewExtensionPrompts.mm, DewBrowser.mm and DewEngineTests.
#pragma once

#include <string>

namespace dew::extprompts {

// What Chromium asked: its kind ("install", "reenable", "permissions", "uninstall", ...), the extension, the CefBrowser
// id of its page (0: none, as for a removal or an extension's service worker), its profile's standardized path, and,
// for a removal, the extension that asked for it (empty: the person, from chrome://extensions).
struct Prompt {
  std::string kind;
  std::string extension_id;
  int browser_id = 0;
  std::string profile_path;
  std::string triggering_extension_id;
};

// A decision Dew made on one of its own internal pages, waiting for Chromium's prompt: DewExpectChromeExtensionPrompt.
struct Expectation {
  std::string kind;
  std::string extension_id;  // empty: any id (only the CRX drag test, where the id isn't known before Chrome reads it)
  int page_browser_id = 0;
  bool page_live = false;      // the page still exists and isn't closed
  bool page_internal = false;  // an engine-internal page
  std::string profile_path;    // the page's profile, standardized
  double until = 0;            // system uptime, seconds
};

enum class Fit {
  kDrop,   // expired, or its page is gone: no longer waits
  kSkip,   // a different prompt: it keeps waiting
  kMatch,  // this prompt is the one Dew decided: answered yes, and used up
};

// Whether `prompt` is the one `e` waits for. Same kind and extension, from that internal page; a removal (which has no
// page) from the same profile and asked by no extension: Dew's own removals come from chrome://extensions, so an
// extension's management.uninstall or uninstallSelf for the same extension is the person's to answer.
inline Fit FitOf(const Expectation& e, const Prompt& prompt, double now) {
  if (!e.page_live || e.until < now) {
    return Fit::kDrop;
  }
  if (!e.page_internal || e.kind != prompt.kind || (!e.extension_id.empty() && e.extension_id != prompt.extension_id)) {
    return Fit::kSkip;
  }
  const bool same_page = prompt.browser_id != 0 && prompt.browser_id == e.page_browser_id;
  const bool same_profile = prompt.browser_id == 0 && prompt.kind == "uninstall" && !e.profile_path.empty() &&
                            e.profile_path == prompt.profile_path && prompt.triggering_extension_id.empty();
  return same_page || same_profile ? Fit::kMatch : Fit::kSkip;
}

enum class Route {
  kAbort,             // Dew is quitting: nobody answers
  kDecline,           // from an internal page, and not one Dew expected: nobody may say yes for it
  kPermissionPrompt,  // re-enable with new permissions, or an extension's permissions.request: Dew's permissions prompt
  kRemovalPrompt,     // Dew's removal prompt
  kPageInstall,       // the page's own install flow (the Web Store's, with its workspace scope)
  kInstallRequest,    // Dew's install prompt, with no page (a dropped .crx, an extension's install)
};

// Where a prompt no expectation took goes. `page_live`: its browser id is a page of Dew's that isn't closed;
// `page_internal`: that page (even closed) is engine-internal.
inline Route RouteOf(const std::string& kind, bool page_live, bool page_internal, bool quitting) {
  if (quitting) {
    return Route::kAbort;
  }
  if (page_internal) {
    return Route::kDecline;
  }
  if (kind == "permissions" || kind == "reenable") {
    return Route::kPermissionPrompt;
  }
  if (kind == "uninstall") {
    return Route::kRemovalPrompt;
  }
  return page_live ? Route::kPageInstall : Route::kInstallRequest;
}

// Whether a manifest is a Chrome theme, or possibly one. Dew draws its own window, so a theme would recolour nothing
// Dew shows: Dew installs none. A manifest Dew's strict JSON reader can't read (Chrome's takes
// comments and trailing commas) counts as one when its text has the key `"theme"` anywhere, so a possible theme is
// caught; a readable one only by its top-level key.
inline bool IsPossibleTheme(bool manifest_read, bool manifest_has_theme, bool manifest_text_has_theme_key) {
  return manifest_read ? manifest_has_theme : manifest_text_has_theme_key;
}

enum class StoreCall {
  kDeclineTheme,  // a theme, or possibly one: never installed, and the store's call ends as canceled
  kToChrome,      // goes on to Chrome at once: with patch 0032 Chrome asks Dew, without it Chrome's own dialog asks
  kAskFirst,      // a private page, where Chrome can't install: Dew asks, then installs into the shared profile itself
};

// What a Web Store page's install call does. A theme is declined on every engine, before anything else: Chrome
// installs a store theme without asking anyone (ExtensionInstallPrompt::ShowDialog), so letting it go on would install
// it. A private page's call never reaches Chrome; the rest go on to Chrome.
inline StoreCall StoreCallOf(bool possible_theme, bool private_page) {
  if (possible_theme) {
    return StoreCall::kDeclineTheme;
  }
  return private_page ? StoreCall::kAskFirst : StoreCall::kToChrome;
}

}  // namespace dew::extprompts
