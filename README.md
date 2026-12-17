# mini-dew

An unofficial source fork of [Dew at febbe12](https://github.com/computer-agent-labs/dew/tree/febbe128b2bed9d199215452b5aeb7571b86fcbc), a macOS browser with workspaces, split pages and a CLI for agents. Computer Agent Labs does not maintain or support this fork.

The default checkout contains the browser, helpers, CLI, runtime resources and build tools. It uses the same pinned Chromium engine, Swift packages and Release optimizations as upstream. The smaller checkout saves source storage. The engine download and installed browser still account for most of the disk space.

## Build for local use

Use Apple silicon, Xcode 27, Homebrew and Python 3. Run `make` to install missing build tools, fetch and verify the engine, and build `build/DerivedData/Build/Products/Release/Dew.app`. Run `make build` for subsequent builds. For Intel or universal builds use `make ARCH=x86_64` or `make ARCH=universal`.

**Release shares the upstream bundle ID and can open an existing Dew profile.** For a separate development identity, set `DEW_BUNDLE_ID = local.minidev.browser` in the ignored file `Config/identity.local.xcconfig` before building. As upstream documents in Config/App.xcconfig, a custom identity changes credential storage and disables updates. The public source has no hosted account backend configured.

## Development and verification

Tests, the E2E harness, performance tools, engine patch sources and developer documentation live in the pinned upstream snapshot. To test this checkout's production sources with that harness, run these commands from the repository root after calling `make`. They create a separate temporary tree and reuse the local engine.

```sh
checks=$(mktemp -d) &&
git clone --revision=febbe128b2bed9d199215452b5aeb7571b86fcbc --depth 1 https://github.com/computer-agent-labs/dew.git "$checks" &&
rsync -a --delete --exclude='/DewApp/Testing/' Sources/ "$checks/Sources/" &&
ln -s "$PWD/ThirdParty" "$checks/ThirdParty" &&
make -C "$checks" test UNIT_ALL=1
```

This uses Git 2.49 or later and upstream's test project. Run `make build` in this checkout to check the reduced project itself. See [upstream build and performance instructions](https://github.com/computer-agent-labs/dew/blob/febbe128b2bed9d199215452b5aeb7571b86fcbc/HACKING.md) for more.

## Distribution

This source retains upstream branding for local use. Before distributing a product, review [TRADEMARKS.md](TRADEMARKS.md) and change the name, icons, bundle ID, update feed and server. See [LICENSE](LICENSE), [NOTICE](NOTICE) and [third-party notices](Licenses/).
