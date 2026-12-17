#!/bin/zsh
set -eu
app="$BUILT_PRODUCTS_DIR/$DEW_APP_NAME.app"
mkdir -p "$app/Contents/Helpers" "$app/Contents/PlugIns"
ditto "$BUILT_PRODUCTS_DIR/dew" "$app/Contents/Helpers/dew"
ditto "$BUILT_PRODUCTS_DIR/DewDockTile.docktileplugin" "$app/Contents/PlugIns/DewDockTile.docktileplugin"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
APP="$app"
FW_DIR="$app/Contents/Frameworks"
IDENTITY="$identity"
WANT_ARCHS=(${=${ARCHS:-arm64}})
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
codesign --force --sign "$identity" "$app/Contents/PlugIns/DewDockTile.docktileplugin"
codesign --force --sign "$identity" --entitlements "$SRCROOT/Config/Dew.entitlements" "$app"
