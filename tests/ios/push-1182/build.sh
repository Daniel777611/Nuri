#!/bin/bash
# Unsigned iOS Simulator build. Do not resolve packages or start a device.
set -euo pipefail
umask 077
[[ $# -eq 1 ]] || { echo "usage: bash build.sh staged/src" >&2; exit 2; }
kit=$(cd "$(dirname "$0")" && pwd -P)
cd "$1"
[[ "$(basename "$PWD")" != DD && ! -L ../DD ]]
python3 -B - "$kit" <<'PY'
from pathlib import Path as P
import hashlib, json, sys
assert __debug__
record = json.loads(P('../staged.json').read_bytes())
assert record['bundle'] == "com.ordashtech.nuri.qa.dynamic1182"
assert record['build'] == '1182'
def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()
for name, sha in record['kit'].items():
    assert digest(P(sys.argv[1])/name) == sha, name
files = {}
for path in P('.').rglob('*'):
    assert not path.is_symlink()
    if path.is_file(): files[path.as_posix()] = digest(path)
assert record['files'] == files
assert "RouteFixture.configuration()" in P("Alpha/AlphaAPI.swift").read_text()
assert "RouteFixture" in P("Alpha/AlphaApp.swift").read_text()
assert "runRouteFixture()" in P("Alpha/AlphaForYou.swift").read_text()
assert "runHomeFixture()" in P("Alpha/AlphaHome.swift").read_text()
assert "runDetailFixture()" in P("Alpha/AlphaForYou.swift").read_text()
PY
out=$(cd .. && pwd -P)
log=$(mktemp "$out/build.XXXXXXXX")
echo "Compiler log: $log"
xcodebuild -quiet -project Alpha.xcodeproj -scheme Alpha -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$out/DD" -configuration Release -disableAutomaticPackageResolution -skipPackageUpdates \
    -jobs 2 ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES SWIFT_COMPILATION_MODE=incremental \
    SWIFT_OPTIMIZATION_LEVEL=-Onone SWIFT_VERSION=5.0 DEBUG_INFORMATION_FORMAT=dwarf \
    COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_ENTITLEMENTS= CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= build >"$log" 2>&1 || {
    grep -E 'error:|BUILD FAILED' "$log" | head -25 | cut -c1-280 || true
    exit 1
}
app="$out/DD/Build/Products/Release-iphonesimulator/Alpha.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = com.ordashtech.nuri.qa.dynamic1182
test "$(plutil -extract DTPlatformName raw "$app/Info.plist")" = iphonesimulator
test ! -e "$app/embedded.mobileprovision"
echo "Built offline push reader simulator: $app"
