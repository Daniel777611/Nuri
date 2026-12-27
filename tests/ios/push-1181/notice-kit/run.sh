#!/bin/bash
set -euo pipefail
umask 077
[[ $# -ge 3 && $# -le 4 ]] || { echo 'usage: bash run.sh native-ios work-directory simulator-udid [all|build|test|Cold|Warm|NoAI]' >&2; exit 2; }
kit=$(cd "$(dirname "$0")" && pwd -P)
src=$(cd "$1" && pwd -P)
id=$3
mode=${4:-all}
[[ "$id" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
case "$mode" in
    all|build) python3 -B "$kit/stage.py" "$src" "$2" ;;
    test|Cold|Warm|NoAI) ;;
    *) exit 2 ;;
esac
cd "$2"
work=$(pwd -P)
bid=com.ordashtech.nuri.qa.notice1181
app="$work/DD/Build/Products/Release-iphonesimulator/Alpha.app"
testspec="$work/ui/DD/Build/Products/Lean.xctestrun"
dest="platform=iOS Simulator,id=$id"
if [[ "$mode" == build || "$mode" == all ]]; then
    flags=(-jobs 2 -skipPackageUpdates -disableAutomaticPackageResolution "ARCHS=$(uname -m)" COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_ENTITLEMENTS= CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=)
    echo "Building isolated app"
    xcodebuild -quiet -project src/Alpha.xcodeproj -scheme Alpha -configuration Release \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/DD" "${flags[@]}" \
        ONLY_ACTIVE_ARCH=YES SWIFT_COMPILATION_MODE=incremental SWIFT_OPTIMIZATION_LEVEL=-Onone \
        DEBUG_INFORMATION_FORMAT=dwarf build > app.log 2>&1 || { tail -30 app.log; exit 1; }
    echo "Building test runner"
    xcodebuild -quiet -project ui/Acceptance.xcodeproj -scheme Acceptance -destination "$dest" \
        -derivedDataPath "$work/ui/DD" "${flags[@]}" -parallel-testing-enabled NO \
        SWIFT_ENABLE_EXPLICIT_MODULES=NO CLANG_ENABLE_EXPLICIT_MODULES=NO \
        MODULE_CACHE_DIR="$work/ui-cache" build-for-testing > ui.log 2>&1 || { tail -30 ui.log; exit 1; }
    python3 -B - <<'PY'
from pathlib import Path
import plistlib
p, = Path("ui/DD/Build/Products").glob("Acceptance_*.xctestrun")
o = plistlib.loads(p.read_bytes())
o["Acceptance"].update(PreferredScreenCaptureFormat="screenshots",
                       SystemAttachmentLifetime="deleteAlways", UserAttachmentLifetime="keepAlways")
(p.parent / "Lean.xctestrun").write_bytes(plistlib.dumps(o))
PY
fi
test -s "$testspec"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bid"
test "$(plutil -extract DTPlatformName raw "$app/Info.plist")" = iphonesimulator
test ! -e "$app/embedded.mobileprovision"
python3 -B - "$src" "$kit" <<'PY'
import sys, json, hashlib
from pathlib import Path
src, kit = map(Path, sys.argv[1:])
record = json.loads(Path("staged.json").read_text())
for folder, key in ((src, "original"), (Path("src"), "staged")):
    assert record[key] == {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (folder / "Alpha").glob("*.swift")}, "Rebuild for changed Swift inputs"
assert (kit/"Acceptance.swift").read_bytes() == Path("ui/Acceptance.swift").read_bytes()
print("Checked build", record["build"])
PY
[[ "$mode" != build ]] || exit 0
initial=$(xcrun simctl get_app_container "$id" "$bid" app 2>/dev/null || true)
if [[ -z "$initial" ]] || ! cmp -s "$initial/Alpha" "$app/Alpha" ||
    { [[ -f "$app/Alpha.debug.dylib" ]] && ! cmp -s "$initial/Alpha.debug.dylib" "$app/Alpha.debug.dylib"; }; then
    xcrun simctl install "$id" "$app"
fi
# Prefer the process of this exact installed simulator bundle. Do not
# enumerate launch services inside the device during banner delivery.
installed=$(xcrun simctl get_app_container "$id" "$bid" app)
cmp "$installed/Alpha" "$app/Alpha"
if [[ -f "$app/Alpha.debug.dylib" ]]; then cmp "$installed/Alpha.debug.dylib" "$app/Alpha.debug.dylib"; fi
notice_pid() {
    ps -Ao pid=,comm= | awk -v path="$installed/Alpha" 'index($0, path) {print $1}'
}
run_case() {
    local name=$1 dir log pid
    dir=$(mktemp -d "$work/$name.XXXXXX")
    log="$dir/run.log"
    echo "Running $name in $dir"
    xcodebuild -xctestrun "$testspec" -destination "$dest" -parallel-testing-enabled NO \
        -maximum-concurrent-test-simulator-destinations 1 -collect-test-diagnostics never \
        -test-timeouts-enabled YES -default-test-execution-time-allowance 360 \
        -resultBundlePath "$dir/result.xcresult" "-only-testing:Acceptance/Acceptance/test$name" \
        test-without-building > "$log" 2>&1 &
    pid=$!
    if [[ "$name" != NoAI ]]; then
        echo '{"aps":{"alert":{"title":"NuriQA'"$name"'","body":"Open synthetic notice"}},"notification_id":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"}' > "$dir/fixture.apns"
        for n in {1..420}; do
            if grep -q READY_TO_PUSH "$log"; then
                notice_pid > "$dir/before"
                xcrun simctl push "$id" "$bid" "$dir/fixture.apns" || { wait "$pid" || true; return 1; }
                break
            fi
            kill -0 "$pid" 2>/dev/null || break
            sleep 1
        done
    fi
    wait "$pid" || { tail -32 "$log"; return 1; }
    grep -q 'TEST EXECUTE SUCCEEDED' "$log"
    if [[ "$name" == NoAI ]]; then
        grep 'NO_AI_CONFIRMED' "$log"
    else
        notice_pid > "$dir/after"
        grep -E 'MAIN_CHAT_CONFIRMED|EDITOR_GEOMETRY|DRAFT_RETAINED|RETURNED_HOME' "$log"
        grep -q 'RETURNED_HOME' "$log"
        if [[ "$name" == Warm ]]; then
            local before after
            before=$(awk '$1 ~ /^[0-9]+$/ {print $1; exit}' "$dir/before")
            after=$(awk '$1 ~ /^[0-9]+$/ {print $1; exit}' "$dir/after")
            [[ -n "$before" && "$before" == "$after" ]] || { echo "Warm PID continuity unverified" >&2; return 1; }
        fi
    fi
    echo "PASS $name"
}
case "$mode" in
    all|test) for name in Cold Warm NoAI; do run_case "$name"; done ;;
    *) run_case "$mode" ;;
esac
