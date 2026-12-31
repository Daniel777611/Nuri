#!/bin/bash
set -euo pipefail
umask 077
udid="$1"; out="$(cd "$2" && pwd -P)"
bundle=com.ordashtech.nuri.qa.anna1189
app="$out/DD/Build/Products/Release-iphonesimulator/Alpha.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bundle"
test "$(plutil -extract DTPlatformName raw "$app/Info.plist")" = iphonesimulator
test ! -e "$app/embedded.mobileprovision"
xcrun simctl bootstatus "$udid" -b >"$out/boot.log"
xcrun simctl install "$udid" "$app"
container="$(xcrun simctl get_app_container "$udid" "$bundle" data)"
file="$container/Documents/results.txt"
test -n "$container"
if [[ -e "$file" ]]; then mv "$file" "$out/previous-$(date +%s).txt"; fi
xcrun simctl launch --terminate-running-process "$udid" "$bundle"
for i in {1..180}; do
  if [[ -e "$file" ]] && grep -qE '^(FAIL|COMPLETE)' "$file"; then break; fi
  sleep 1
done
test -f "$file"
cp "$file" "$out/results.txt"
cat "$out/results.txt"; echo
grep -q '^COMPLETE' "$out/results.txt"
