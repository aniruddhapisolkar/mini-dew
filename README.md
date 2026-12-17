# mini-dew

Experimental macOS WebKit fork of [Dew](https://github.com/computer-agent-labs/dew/tree/febbe128b2bed9d199215452b5aeb7571b86fcbc). The original AppKit interface now uses the system WebKit engine for every page. Computer Agent Labs does not maintain or support this fork.

## Install on Apple silicon

[Download the DMG](https://github.com/aniruddhapisolkar/mini-dew/releases/download/v0.1.0-preview.2/mini-dew-arm64.dmg) for macOS 15 or later. Open it, drag **Mini Browser** into **Applications**, then eject the disk image. Launch Mini Browser from Applications.

This preview is ad hoc signed and has not been notarized. macOS may block the first launch. The black-and-white icon uses the original sun and wave silhouettes.

## Build

Run `make dmg` to build and package `build/mini-dew-arm64.dmg`.

Use Xcode 27, XcodeGen 2.46 or newer and Python 3 on Apple silicon. Run `make` for a Release build. Homebrew installs XcodeGen if missing. If switching from the [previous Chromium build](https://github.com/aniruddhapisolkar/mini-dew/tree/93eff37a4ed58011ddd1664a716a7a159077ed1c), run `make clean` first to clear previously embedded frameworks.

Open `build/DerivedData/Build/Products/Release/Dew.app`. This development build uses its own bundle ID and profile. It has no hosted backend, uses the development credential stores (including in-memory passwords), and does not update automatically.

## Extensions

On macOS 15.4 or newer, open **Extensions → Install extension** or **+ → Install from ZIP or folder**. Choose a trusted ZIP archive or folder with `manifest.json` at its top level. Review the requested access, click **Install**, then reload open pages.

The browser keeps a copy per shared profile and restores installed extensions and their enabled state on launch. Private and isolated profiles do not load them. Remove the old copy before installing a new version.

This is experimental WebExtension support. Start with simple content scripts. Chrome Web Store installation, automatic updates, toolbar popups, native messaging and full Chrome API compatibility are unavailable. Some existing interface controls still refer to Chromium features.

## Limitations

Chromium DevTools, view source, WebMCP and commands that require the DevTools protocol are unavailable. Website behavior, imports, media, permissions and automation can differ from the Chromium build. Use a separate test profile for evaluation.

The original project uses the [MPL 2.0](LICENSE). See [NOTICE](NOTICE), [third-party notices](Licenses/) and [branding requirements](TRADEMARKS.md) before distribution.
