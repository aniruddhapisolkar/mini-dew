#!/bin/zsh
# Embeds CEF (as a versioned framework) and the helper apps into the app (Dew.app), then re-signs everything.
# Signing: ad hoc by default. A stable identity — DEW_SIGN_IDENTITY, or the first line of the uncommitted
# Config/signing.local (an identity SHA-1 or name from `security find-identity -v -p codesigning`) — keeps macOS privacy
# grants (camera, microphone, screen recording, local network) and Keychain access across rebuilds; ad hoc builds
# are a new app to macOS after every rebuild.
# Called from the "Dew Package" aggregate target (env from Xcode) or manually: embed-cef.sh <app> <products-dir>
# The engine comes from CEF_ROOT (project.yml: the dist for the build's DEW_ARCH), else ThirdParty/cef/current; the
# build's ARCHS (else arm64) are the slices every embedded binary keeps.
set -euo pipefail
APP="${1:-$BUILT_PRODUCTS_DIR/${DEW_APP_NAME:-Dew}.app}"
PRODUCTS="${2:-$BUILT_PRODUCTS_DIR}"
ROOT="${0:A:h:h}"
CEF_DIST="${CEF_ROOT:-$ROOT/ThirdParty/cef/current}"
CEF_SRC="$CEF_DIST/Release/Chromium Embedded Framework.framework"
WANT_ARCHS=(${=${ARCHS:-arm64}})
[[ -d "$CEF_SRC" ]] || { echo "error: no CEF framework at $CEF_SRC (scripts/bootstrap-cef.sh --arch ${DEW_ARCH:-arm64})" >&2; exit 1; }
# An engine without one of the build's slices would make an app that can't open on those Macs: stop here instead.
cef_archs=" $(lipo -archs "$CEF_SRC/Chromium Embedded Framework") "
for a in $WANT_ARCHS; do
  [[ "$cef_archs" == *" $a "* ]] || { echo "error: the engine at ${CEF_DIST:A} has no $a slice (it has:$cef_archs)" >&2; exit 1; }
done
FW_DIR="$APP/Contents/Frameworks"
DEST="$FW_DIR/Chromium Embedded Framework.framework"
mkdir -p "$FW_DIR"

IDENTITY="${DEW_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" && -f "$ROOT/Config/signing.local" ]]; then
  IDENTITY="$(sed -n '1{s/^[[:space:]]*//;s/[[:space:]]*$//;p;}' "$ROOT/Config/signing.local")"
fi
IDENTITY="${IDENTITY:--}"

STAMP="$PRODUCTS/.cef-embedded-stamp"
# Dist path + binary mtime + patch list: a dist rebuilt in place (new Chromium patch) must be re-embedded too.
# A stock dist has no patch list: that's an empty list, not an error (pipefail would end the script here, silently).
# DewChromiumPatches.
SRC_ID="${CEF_DIST:A}|$(stat -f %m "$CEF_SRC/Chromium Embedded Framework")|$(/usr/libexec/PlistBuddy -c 'Print :DewChromiumPatches' "$CEF_SRC/Resources/Info.plist" 2>/dev/null | tr -d ' \n' || true)|$IDENTITY"
if [[ ! -d "$DEST" || ! -f "$STAMP" || "$(cat "$STAMP")" != "$SRC_ID" ]]; then
  rm -rf "$DEST"
  mkdir -p "$DEST/Versions/A"
  rsync -a "$CEF_SRC/" "$DEST/Versions/A/"
  ln -sfn A "$DEST/Versions/Current"
  ln -sfn "Versions/Current/Chromium Embedded Framework" "$DEST/Chromium Embedded Framework"
  ln -sfn Versions/Current/Resources "$DEST/Resources"
  ln -sfn Versions/Current/Libraries "$DEST/Libraries"
  echo "$SRC_ID" > "$STAMP"
  codesign --force --sign "$IDENTITY" --timestamp=none "$DEST/Versions/A/Libraries/"*.dylib >/dev/null
  codesign --force --sign "$IDENTITY" --timestamp=none "$DEST" >/dev/null
fi

# The helpers wear the app's icon (Activity Monitor, a macOS prompt naming one): its .icns alone, the one the app's asset
# catalog made (AppIcon, or AppIconDev in local builds), not five more copies of the catalog. The bundle's date is touched:
# macOS keeps an app's icon until that changes, and rsync keeps the built one's.
ICON="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APP/Contents/Info.plist" 2>/dev/null || true)"
CEF_ORIG="@executable_path/../Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework"
CEF_HELPER="@executable_path/../../../Chromium Embedded Framework.framework/Chromium Embedded Framework"
for H in "Dew Helper" "Dew Helper (GPU)" "Dew Helper (Renderer)" "Dew Helper (Plugin)" "Dew Helper (Alerts)"; do
  rsync -a --delete "$PRODUCTS/$H.app" "$FW_DIR/"
  if [[ -n "$ICON" && -f "$APP/Contents/Resources/$ICON.icns" ]]; then
    mkdir -p "$FW_DIR/$H.app/Contents/Resources"
    cp "$APP/Contents/Resources/$ICON.icns" "$FW_DIR/$H.app/Contents/Resources/"
    /usr/libexec/PlistBuddy -c "Delete :CFBundleIconFile" "$FW_DIR/$H.app/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string $ICON" "$FW_DIR/$H.app/Contents/Info.plist"
    touch -c "$FW_DIR/$H.app"
  fi
  install_name_tool -change "$CEF_ORIG" "$CEF_HELPER" "$FW_DIR/$H.app/Contents/MacOS/$H"
  if [[ -f "$FW_DIR/$H.app/Contents/MacOS/$H.debug.dylib" ]]; then
    install_name_tool -change "$CEF_ORIG" "$CEF_HELPER" "$FW_DIR/$H.app/Contents/MacOS/$H.debug.dylib"
    codesign --force --sign "$IDENTITY" --timestamp=none "$FW_DIR/$H.app/Contents/MacOS/$H.debug.dylib" >/dev/null
  fi
  codesign --force --sign "$IDENTITY" --timestamp=none "$FW_DIR/$H.app" >/dev/null
done
# The `dew` command line tool, in Contents/Helpers (its link on the PATH finds the app from there). Never in
# Contents/MacOS: on a case-insensitive disk `dew` there is the app's executable, `Dew`. A bundle built before it moved
# may have the executable under that spelling: it gets its own name back. On a case-sensitive disk the two are different
# files and `dew` is the old tool: it goes.
for f in "$APP/Contents/MacOS"/*(N); do
  [[ ${f:t} == dew ]] || continue
  if [[ "$f" -ef "${f:h}/Dew" ]]; then mv "$f" "$f.case" && mv "$f.case" "${f:h}/Dew"; else rm -f "$f"; fi
done
if [[ -f "$PRODUCTS/dew" ]]; then
  mkdir -p "$APP/Contents/Helpers"
  ditto "$PRODUCTS/dew" "$APP/Contents/Helpers/dew"
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/Helpers/dew" >/dev/null
fi
# The SigmaOS passwords helper, in Contents/Library, copied in UNTOUCHED. It is signed by SigmaOS, timestamped, and kept
# prebuilt in Private/ (docs/public-repo.md), so never re-sign it and never --deep over it (the final app sign below is
# not --deep, by design). The prebuilt app is checked against its source first, so a stale or tampered helper fails the
# build. There is one helper: it trusts only the production Dew (com.dewbrowser.macos, Dew's release Developer ID). A
# dev build embeds the same artifact but never launches it (SigmaOSPasswordImportFlow refuses a non-production
# identity), so no dev-only helper that would trust a dev caller is ever built or shipped. Only a build with Private/
# has it, and there it is required: the app's DewPrivateExpected (from DEW_PRIVATE_EXPECTED, Config/Backend.xcconfig,
# which this aggregate target doesn't read itself) says which. A public build has none, and its SigmaOS import finds no
# helper.
rm -rf "$APP/Contents/Library/PasswordsExport.app"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :DewPrivateExpected' "$APP/Contents/Info.plist" 2>/dev/null)" == YES ]]; then
  PASSWORDS_HELPER="$ROOT/Private/Helpers/PasswordsExport/prebuilt/PasswordsExport.app"
  [[ -d "$PASSWORDS_HELPER" ]] || { echo "error: the SigmaOS passwords helper is missing from Private/" >&2; exit 1; }
  "$ROOT/Private/scripts/check-passwords-helper.sh" >/dev/null
  mkdir -p "$APP/Contents/Library"
  ditto "$PASSWORDS_HELPER" "$APP/Contents/Library/PasswordsExport.app"
  # The copy kept its own signature (ditto preserves it); fail loudly if not.
  codesign --verify --strict "$APP/Contents/Library/PasswordsExport.app" >/dev/null
fi
rmdir "$APP/Contents/Library" 2>/dev/null || true
# Embedded universal frameworks keep only the build's slices (ARCHS): an arm64 build drops their x86_64 slices, an
# x86_64 build their arm64 ones, a universal build keeps both. Returns 0 when it changed the binary (it needs signing
# again), 1 when there was nothing to drop. A binary missing one of the build's slices fails the build.
thin_to_build_archs() {
  local bin="$1"
  [[ -e "$bin" ]] || return 1
  local resolved="${bin:A}"
  local -a have keep
  have=(${=$(lipo -archs "$resolved" 2>/dev/null || true)})
  (( ${#have} )) || return 1
  local a
  for a in $WANT_ARCHS; do
    (( ${have[(Ie)$a]} )) || { echo "error: ${bin#$APP/} has no $a slice (it has: $have)" >&2; exit 1; }
  done
  for a in $have; do (( ${WANT_ARCHS[(Ie)$a]} )) || { keep=($WANT_ARCHS); break; }; done
  (( ${#keep} )) || return 1
  local tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/dew-thin.XXXXXX")"
  if (( ${#keep} == 1 )); then
    lipo -thin "$keep[1]" "$resolved" -output "$tmp" || { rm -f "$tmp"; return 1; }
  else
    local -a extract=(); for a in $keep; do extract+=(-extract "$a"); done
    lipo "$resolved" "${extract[@]}" -output "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 755 "$tmp"
  mv -f "$tmp" "$resolved"
}
SQLCIPHER_FW="$FW_DIR/SQLCipher.framework"
if [[ -e "$SQLCIPHER_FW/SQLCipher" ]]; then
  chmod -R u+w "$SQLCIPHER_FW"
  if thin_to_build_archs "$SQLCIPHER_FW/SQLCipher"; then
    if [[ "$IDENTITY" == "-" ]]; then
      codesign --force --sign "$IDENTITY" --timestamp=none "$SQLCIPHER_FW" >/dev/null
    fi
  fi
fi
SPARKLE_FW="$FW_DIR/Sparkle.framework"
if [[ -d "$SPARKLE_FW/Versions/B" ]]; then
  chmod -R u+w "$SPARKLE_FW"
  # Dew is not sandboxed (release packaging's `sign_sparkle`); drop unused XPCServices and slices.
  sparkle_changed=0
  if [[ -d "$SPARKLE_FW/Versions/B/XPCServices" ]]; then
    rm -rf "$SPARKLE_FW/Versions/B/XPCServices"
    sparkle_changed=1
  fi
  AUTOU_ENT=""
  {
    if [[ -f "$SPARKLE_FW/Versions/B/Autoupdate" ]]; then
      AUTOU_ENT="$(mktemp "${TMPDIR:-/tmp}/sparkle-autoupdate-ent.XXXXXX")"
      if ! codesign -d --entitlements :- "$SPARKLE_FW/Versions/B/Autoupdate" > "$AUTOU_ENT" 2>/dev/null || [[ ! -s "$AUTOU_ENT" ]]; then
        rm -f "$AUTOU_ENT"
        AUTOU_ENT=""
      fi
    fi
    for sp_bin in "$SPARKLE_FW/Versions/B/Sparkle" "$SPARKLE_FW/Versions/B/Autoupdate" "$SPARKLE_FW/Versions/B/Updater.app/Contents/MacOS/Updater"; do
      if thin_to_build_archs "$sp_bin"; then
        sparkle_changed=1
      fi
    done
    if (( sparkle_changed )) || [[ "$IDENTITY" != "-" ]]; then
      if [[ -f "$SPARKLE_FW/Versions/B/Autoupdate" ]]; then
        if [[ -n "$AUTOU_ENT" ]]; then
          codesign --force --sign "$IDENTITY" --timestamp=none --entitlements "$AUTOU_ENT" "$SPARKLE_FW/Versions/B/Autoupdate" >/dev/null
        else
          codesign --force --sign "$IDENTITY" --timestamp=none "$SPARKLE_FW/Versions/B/Autoupdate" >/dev/null
        fi
      fi
      if [[ -d "$SPARKLE_FW/Versions/B/Updater.app" ]]; then
        codesign --force --sign "$IDENTITY" --timestamp=none "$SPARKLE_FW/Versions/B/Updater.app" >/dev/null
      fi
      codesign --force --sign "$IDENTITY" --timestamp=none "$SPARKLE_FW" >/dev/null
    fi
  } always {
    [[ -n "$AUTOU_ENT" ]] && rm -f "$AUTOU_ENT"
  }
fi
if [[ "$IDENTITY" != "-" ]]; then
  for fw in "$FW_DIR"/Dew*.framework(N) "$FW_DIR"/SQLCipher.framework(N); do codesign --force --sign "$IDENTITY" --timestamp=none "$fw" >/dev/null; done
fi
# A dev build (the dev bundle id) shows as "Dew <Feature> (Dev)" in the Dock and
# ⌘-Tab (scripts/dev-name.sh, after this checkout's folder), never plain "Dew". macOS shows an app by its bundle's
# file name
# unless Info.plist says the name is localized, and that only takes when the plain names match the file name: so
# Info.plist keeps "Dew" and the shown name is the English localization. The bundle stays Dew.app (scripts and CEF find
# it by name). Any other build drops what a dev build left in the same bundle.
STRINGS="$APP/Contents/Resources/en.lproj/InfoPlist.strings"
bundle_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")"
if [[ "$bundle_id" == com.dewbrowser.macos.dev ]]; then
  source "$ROOT/scripts/dev-name.sh"
  shown="$(dew_dev_name)"
  mkdir -p "${STRINGS:h}"
  printf '"CFBundleDisplayName" = "%s";\n"CFBundleName" = "%s";\n' "$shown" "$shown" > "$STRINGS"
  /usr/libexec/PlistBuddy -c "Delete :LSHasLocalizedDisplayName" "$APP/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :LSHasLocalizedDisplayName bool true" "$APP/Contents/Info.plist"
else
  shown="$(/usr/libexec/PlistBuddy -c "Print :CFBundleName" "$APP/Contents/Info.plist")"
  rm -f "$STRINGS"
  /usr/libexec/PlistBuddy -c "Delete :LSHasLocalizedDisplayName" "$APP/Contents/Info.plist" 2>/dev/null || true
fi
# The Alerts helper (sites' notifications that stay until dismissed) shows as the app, as Chrome's
# does: macOS's notification prompt and its row in System Settings › Notifications say "Dew" (a dev build's own
# name in a dev build), not "Dew Helper (Alerts)". The same localized-name rule as the app's above: the plain names stay
# the bundle's file name, which CEF finds the helper by, and the English localization is the app's name. Its bundle id
# and executable don't change.
ALERTS="$FW_DIR/Dew Helper (Alerts).app"
mkdir -p "$ALERTS/Contents/Resources/en.lproj"
printf '"CFBundleDisplayName" = "%s";\n"CFBundleName" = "%s";\n' "$shown" "$shown" > "$ALERTS/Contents/Resources/en.lproj/InfoPlist.strings"
/usr/libexec/PlistBuddy -c "Delete :LSHasLocalizedDisplayName" "$ALERTS/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :LSHasLocalizedDisplayName bool true" "$ALERTS/Contents/Info.plist"
codesign --force --sign "$IDENTITY" --timestamp=none "$ALERTS" >/dev/null
# The test harness's bundle (project.yml's DewHarness), in Contents/PlugIns where the app loads it (Harness.load). Only
# a Debug build compiles one; any other build (Release, ReleaseE2E: an empty bundle, no executable) drops one a Debug
# build left in the same app. Signed before the app, whose signature covers it.
HARNESS="$APP/Contents/PlugIns/DewHarness.bundle"
if [[ -x "$PRODUCTS/DewHarness.bundle/Contents/MacOS/DewHarness" ]]; then
  mkdir -p "${HARNESS:h}"
  rsync -a --delete "$PRODUCTS/DewHarness.bundle/" "$HARNESS/"
  codesign --force --sign "$IDENTITY" --timestamp=none "$HARNESS" >/dev/null
else
  rm -rf "$HARNESS"
  rmdir "${HARNESS:h}" 2>/dev/null || true
fi
# The Dock tile plug-in (project.yml's DewDockTile), in Contents/PlugIns where the app's NSDockTilePlugIn names it. Every
# build has it. Signed before the app, whose signature covers it.
DOCK_TILE="$APP/Contents/PlugIns/DewDockTile.docktileplugin"
mkdir -p "${DOCK_TILE:h}"
rsync -a --delete "$PRODUCTS/DewDockTile.docktileplugin/" "$DOCK_TILE/"
codesign --force --sign "$IDENTITY" --timestamp=none "$DOCK_TILE" >/dev/null
if [[ -f "$APP/Contents/MacOS/Dew.debug.dylib" ]]; then
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/MacOS/Dew.debug.dylib" >/dev/null
fi
codesign --force --sign "$IDENTITY" --timestamp=none --entitlements "$ROOT/Config/Dew.entitlements" "$APP" >/dev/null
