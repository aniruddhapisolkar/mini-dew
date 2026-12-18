# mini-dew

Experimental macOS WebKit fork of [Dew](https://github.com/computer-agent-labs/dew/tree/febbe128b2bed9d199215452b5aeb7571b86fcbc). The original AppKit interface now uses the system WebKit engine for every page. Computer Agent Labs does not maintain or support this fork.

## Install on Apple silicon

[Download the DMG](https://github.com/aniruddhapisolkar/mini-dew/releases/download/v0.1.0-preview.8/mini-dew-arm64.dmg) for macOS 15 or later. Open it, drag **Mini Browser** into **Applications**, then eject the disk image. Launch Mini Browser from Applications.

This preview is ad hoc signed and has not been notarized. macOS may block the first launch.

## Build

Run `make dmg` to build and package `build/mini-dew-arm64.dmg`.

Use Xcode 27, XcodeGen 2.46 or newer and Python 3 on Apple silicon. Run `make` for a Release build. Homebrew installs XcodeGen if missing. If switching from the [previous Chromium build](https://github.com/aniruddhapisolkar/mini-dew/tree/93eff37a4ed58011ddd1664a716a7a159077ed1c), run `make clean` first to clear previously embedded frameworks.

Open `build/DerivedData/Build/Products/Release/Dew.app`. This development build uses its own bundle ID and profile. It has no hosted backend, uses the development credential stores (including in-memory passwords), and does not update automatically.

## Extensions

On macOS 15.4 or newer, Dew loads Chromium extensions natively through WebKit (`WKWebExtension`) paired with a compatibility staging and API bridge layer (`ChromeExtensionPackager`, `ChromeCompatScript`, `AdBlockRuleConverter`, `WebKitCompatBridge`):

- **Install sources**: Open **Extensions → Install extension** or **+ → Install from `.crx`, `.zip`, or folder**, drop raw `.crx`/`.zip` packages directly into the profile's `WebExtensions` folder, or install directly from the Chrome Web Store (**Add to Dew** on `chromewebstore.google.com`). CRX2/CRX3 signatures are parsed for authentic 32-character Chrome extension IDs.
- **Profiles & isolation**: Installed extensions are normalized once per shared profile, restore automatically with enabled/disabled state across launches, respect private window opt-ins, and can be assigned per-workspace in isolated profiles.
- **Supported surfaces & blockers**: Supports MV2 and MV3 backgrounds (`service_worker`, `scripts`, persistent `background.page`), `chrome-extension://` tabs/options/side panels, toolbar popups, keyboard commands, context menu items, native messaging hosts, and polyfilled Chrome APIs (`chrome.privacy`, `chrome.bookmarks` backed by Shelves, `chrome.history`, `chrome.downloads`, `chrome.notifications`, `chrome.sidePanel`, `chrome.offscreen`, `chrome.management`, `chrome.browsingData`, `chrome.storage.managed`). MV2 ad blockers declaring `webRequestBlocking` (such as uBlock Origin MV2) compile bundled filter lists into `WKContentRuleList` blockers in WebKit alongside a `webRequestBlocking` dynamic feedback bridge.
- **Known limits**: WebKit MV2/MV3 differences remain for extensions requiring blocking synchronous `webRequest` header rewriting before network send, non-declarative Chrome-only APIs not backed by macOS/WebKit equivalents, or extensions whose bundled startup code enforces browser-specific microtask timing checks.

## Limitations

Chromium DevTools, view source, WebMCP and commands that require the DevTools protocol are unavailable. Website behavior, imports, media, permissions and automation can differ from the Chromium build. Use a separate test profile for evaluation.

The original project uses the [MPL 2.0](LICENSE). See [NOTICE](NOTICE), [third-party notices](Licenses/) and [branding requirements](TRADEMARKS.md) before distribution.
