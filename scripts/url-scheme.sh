#!/bin/bash
# Adds the `dew` URL scheme to a built app's Info.plist, for published builds only (a build counter above 0). Other apps
# can then open `dew://` addresses, of which Dew answers only the ones `DewOwnLink.fromOtherApps` lists (a report's
# Open in Dew button: `dew://report/<code>`). Dev builds (counter 0) leave it out, so a developer's copies never take
# someone's link. Run from the app target's post-build step with the Info.plist's path.
#   CURRENT_PROJECT_VERSION=<build counter> scripts/url-scheme.sh <Info.plist>
set -euo pipefail
plist="$1"
[ "${CURRENT_PROJECT_VERSION:-0}" = "0" ] && exit 0
/usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes" "$plist" 2>/dev/null | grep -q "^ *dew$" && exit 0
/usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes" "$plist" >/dev/null 2>&1 || /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" "$plist"
n=0
while /usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes:$n" "$plist" >/dev/null 2>&1; do n=$((n + 1)); done
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$n dict" "$plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$n:CFBundleURLName string Dew link" "$plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$n:CFBundleURLSchemes array" "$plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:$n:CFBundleURLSchemes:0 string dew" "$plist"
