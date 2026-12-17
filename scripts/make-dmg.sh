#!/bin/bash
set -euo pipefail
src=${1:?Pass the built app path}
mkdir -p build
stage=$(mktemp -d "$PWD/build/dmg.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Mini Browser.app"
codesign --verify --deep --strict "$src"
ditto "$src" "$app"
while IFS= read -r -d '' binary; do
  if file -b "$binary" | grep -q Mach-O; then
    [[ $(lipo -archs "$binary") == arm64 ]] || { echo "Expected arm64 only in $binary" >&2; exit 1; }
  fi
done < <(find "$app" -type f -print0)
for key in CFBundleName CFBundleDisplayName; do
  plutil -replace "$key" -string "Mini Browser" "$app/Contents/Info.plist"
done
codesign --force --sign - --entitlements Config/Dew.entitlements "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -fs HFS+ -volname "Mini Browser" -srcfolder "$stage" -format ULMO build/mini-dew-arm64.dmg
hdiutil verify build/mini-dew-arm64.dmg
