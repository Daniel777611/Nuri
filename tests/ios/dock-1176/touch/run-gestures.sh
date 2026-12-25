#!/bin/bash
# Run only against a previously staged, offline, unsigned 1176 QA simulator build.
set -euo pipefail
umask 077
[[ $# -eq 2 ]] || { echo "usage: bash run-gestures.sh /path/to/staged/src booted-ios-simulator-udid" >&2; exit 2; }
root=$(cd "$(dirname "$0")" && pwd -P)
src=$(cd "$1" && pwd -P)
device=$2
out=$(mktemp -d "$(dirname "$src")/gestures.XXXXXXXX")
echo "Evidence: $out"
python3 -B - "$src" "$device" "$out" "$root/.." <<'PY'
import hashlib, json, plistlib, re, subprocess, sys
from pathlib import Path
if not __debug__:
    raise SystemExit("Enable Python assertions")
src, device, out = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
assert re.fullmatch(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", device)
bundle = "com.ordashtech.nuri.qa.dock1176"
stage = src.parent / "staged.json"
record = json.loads(stage.read_bytes())
assert record["bundle"] == bundle
def sha(path):
    assert path.is_file() and not path.is_symlink()
    return hashlib.sha256(path.read_bytes()).hexdigest()
for relative, digest in record["files"].items():
    path = src / relative
    assert src in path.resolve(strict=True).parents and sha(path) == digest, relative
fixture = (src/"Alpha/AlphaApp.swift").read_text()
assert all(key in fixture for key in (bundle, "targetEnvironment(simulator)", "RouteFixture", "URLProtocol.registerClass"))
assert "RouteFixture.configuration()" in (src/"Alpha/AlphaAPI.swift").read_text()
assert "runRouteFixture()" in (src/"Alpha/AlphaForYou.swift").read_text(), "Prepare the kit before staging"
app = src.parent / "DD/Build/Products/Release-iphonesimulator/Alpha.app"
info = plistlib.loads((app/"Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == bundle and info["DTPlatformName"] == "iphonesimulator"
assert not (app/"embedded.mobileprovision").exists()
def sim(*args):
    return subprocess.check_output(["xcrun", "simctl", *map(str, args)], timeout=320, text=True).strip()
devices = json.loads(sim("list","devices","booted","--json"))["devices"]
assert any(d["state"] == "Booted" and d["udid"].lower() == device.lower()
           for runtime, items in devices.items() if ".iOS-" in runtime for d in items), "Booted iOS QA simulator required"
assert info["CFBundleVersion"]=="1176"
for name,digest in record['kit'].items():
    assert sha(Path(sys.argv[4])/name)==digest
sim("install", device, app)
installed = Path(sim("get_app_container", device, bundle, "app")).resolve(strict=True)
executable = info["CFBundleExecutable"]
digest = sha(app/executable)
assert sha(installed/executable) == digest
libraries = {}
if (app/"Alpha.debug.dylib").exists():
    libraries["installedDebugDylib"] = sha(installed/"Alpha.debug.dylib")
    assert libraries["installedDebugDylib"] == sha(app/"Alpha.debug.dylib")
(out/"inputs.json").write_text(json.dumps(dict(bundle=bundle, version=info["CFBundleVersion"],
    stage=sha(stage), installedExecutable=digest, **libraries), indent=2) + "\n")
PY

result=0
# Let Xcode write per-user workspace data only inside the evidence directory.
mkdir "$out/Runner"
cp -R "$root/RouteGestures.xcodeproj" "$root/RouteGestures.swift" "$out/Runner/"
xcodebuild -project "$out/Runner/RouteGestures.xcodeproj" -scheme RouteGestures \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$(dirname "$src")/RunnerDD" \
    -disableAutomaticPackageResolution -skipPackageUpdates -jobs 1 \
    -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
    -collect-test-diagnostics never -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 300 -maximum-test-execution-time-allowance 480 \
    -resultBundlePath "$out/result.xcresult" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO \
    test > "$out/test.log" 2>&1 || result=$?
tail -24 "$out/test.log" | cut -c1-250
if [[ -d "$out/result.xcresult" ]]; then
    xcrun xcresulttool export attachments --path "$out/result.xcresult" --output-path "$out/attachments" > "$out/export.log" || result=1
    xcrun xcresulttool get test-results summary --path "$out/result.xcresult" > "$out/summary.json" || result=1
fi
if [[ "$result" -ne 0 ]]; then
    grep -E 'error:|failed|Failed' "$out/test.log" | head -20 | cut -c1-260 || true
    exit "$result"
fi
python3 -B - "$out" <<'PY'
import json, sys
from pathlib import Path
out = Path(sys.argv[1])
summary = json.loads((out/"summary.json").read_bytes())
if summary["result"] != "Passed" or summary["passedTests"] != 4 or summary["totalTestCount"] != 4:
    raise SystemExit("All four dock and routing tests must pass")
folder = out / "attachments"
entries = json.loads((folder/"manifest.json").read_text())
photos = {}
for test in entries:
    for item in test["attachments"]:
        name = item["suggestedHumanReadableName"]
        if not name.lower().endswith((".png", ".jpg", ".jpeg", ".heic")):
            continue
        file = folder / item["exportedFileName"]
        if file.is_file() and file.stat().st_size > 1024:
            photos[name] = file.name
index = []
for label in ["article-home","article-reader","article-return","video-home","video-reader","video-return","nearby-home","nearby-events",
              "dock-home","dock-push","dock-questions","dock-friends","dock-chat","dock-back","dock-end"]:
    found=[v for k,v in photos.items() if k.startswith(label)]
    assert len(found)==1, (label, found)
    index.append(f"{label}\tattachments/{found[0]}\n")
(out/"screens.tsv").write_text("".join(index))
print("PASS: four gesture tests, fifteen screenshots")
PY
