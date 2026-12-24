#!/bin/bash
# Run individual scenarios against a booted simulator. No account or backend.
set -euo pipefail
umask 077
[[ $# -ge 4 ]] || { echo "usage: bash run.sh staged/src simulator-udid proof-directory scenario..." >&2; exit 2; }
export SIMCTL="${SIMCTL:-$(xcrun --find simctl)}"
python3 -B - "$@" <<'PY'
import csv, datetime, hashlib, json, os, pathlib, plistlib, re, secrets, subprocess, sys, tempfile, time

P = pathlib.Path
src, device, output, *scenarios = sys.argv[1:]
assert __debug__
assert re.fullmatch(r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}', device)
assert set(scenarios) <= {"U1", "U1Held", "U1Release", "U2", "U2List", "U2Priority", "U2Feed", "U2Scroll", "U2Delivery", "childKeyboard", "U2Held", "U2Release", "U2EN", "U2TW", "U3", "childCollapsed", "childMore", "childBottom",
                          "U1Lab", "U1EnvelopeDay", "U1EnvelopeList", "U1CardDay", "U1Generated", "U1GeneratedList",
                          "U2Day", "U2DayList", "U2DayMismatch", "U2Midnight", "U2Legacy", "U2LongForm",
                          "U2SectionsWin", "U3LongForm", "U4Generated", "U4GeneratedList"}
assert all(re.fullmatch(r'[A-Za-z][A-Za-z0-9_-]{0,71}', case) for case in scenarios)
src = P(src).resolve(strict=True)
base = src.parent
bundle = "com.ordashtech.nuri.qa.reader1172"
stage = base / "staged.json"
assert json.loads(stage.read_bytes())["bundle"] == bundle
app = base / "DD/Build/Products/Release-iphonesimulator/Alpha.app"
info = plistlib.loads((app/"Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == bundle and info["DTPlatformName"] == "iphonesimulator"
assert not (app/"embedded.mobileprovision").exists()

def sim(*args, timeout=75, check=True):
    return subprocess.run([os.environ["SIMCTL"], *map(str, args)], check=check, timeout=timeout,
                          capture_output=True, text=True)

booted = json.loads(sim("list", "devices", "booted", "--json").stdout)["devices"]
if not any(d["udid"].lower() == device.lower() and d["state"] == "Booted"
           for runtime, devices in booted.items() if ".iOS-" in runtime for d in devices):
    raise SystemExit("Expected an already booted iOS simulator")
proof = P(output).resolve()
assert proof != src and src not in proof.parents
proof.mkdir(parents=True, exist_ok=True)
folder = P(tempfile.mkdtemp(prefix="run.", dir=proof))
print("Evidence:", folder, flush=True)
def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()
trace = {"bundle":bundle, "build":info["CFBundleVersion"], "stage":sha(stage),
         "executable":sha(app / info["CFBundleExecutable"])}
(folder/"input.json").write_text(json.dumps(trace, indent=2, sort_keys=True)+"\n")

sim("install", device, app, timeout=90)
container = P(sim("get_app_container", device, bundle, "data").stdout.strip()).resolve(strict=True)
assert container.is_dir() and container.is_absolute()
failures = 0
with (folder/"results.tsv").open("x") as summary:
    writer = csv.writer(summary, delimiter="\t", lineterminator="\n")
    writer.writerow(["index", "case", "result", "reason", "pid", "elapsed_s", "utc", "image"])
    for i, case in enumerate(scenarios, 1):
        start = time.monotonic()
        tag, nonce = f"{i:02d}-{case}", secrets.token_hex(12)
        marker = container / "Documents" / f"reader-{nonce}.txt"
        assert not marker.exists()
        result, reason, pid, image = "FAIL", "launch", "-", "-"
        try:
            locale = ("en", "en_US") if case.endswith("EN") else (
                ("zh-Hant", "zh_TW") if case.endswith("TW") else ("zh-Hans", "zh_CN"))
            launch = sim("launch", "--terminate-running-process", device, bundle,
                         "-ReaderRun", nonce, "-ReaderScenario", case,
                         "-AppleLanguages", f"({locale[0]})", "-AppleLocale", locale[1])
            pid = launch.stdout.strip().rsplit(": ", 1)[-1]
            if not pid.isdigit(): raise ValueError("Missing simulator application pid")
            reason = "marker-timeout"
            deadline = time.monotonic() + 72
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.5)
            if marker.exists():
                assert not marker.is_symlink()
                data = marker.read_text()
                if not data.startswith(f"PASS {case} | "):
                    reason = data.strip()[:140] if data.startswith(f"FAIL {case} | ") else "mismatched-marker"
                    if data.startswith(f"FAIL {case} | "):
                        (folder / f"{tag}-FAIL.txt").write_text(data)
                        image = f"{tag}-FAIL.png"
                        sim("io", device, "screenshot", "--type=png", folder / image)
                    raise ValueError(reason)
                (folder / f"{tag}-PASS.txt").write_text(data)
                reason = "capture"
                time.sleep(1.35)
                path = folder / f"{tag}.png"
                sim("io", device, "screenshot", "--type=png", path)
                if path.stat().st_size <= 10000 or path.read_bytes()[:8] != b'\x89PNG\r\n\x1a\n':
                    raise ValueError("Invalid screenshot")
                result, reason, image = "PASS", "marker", path.name
        except (subprocess.SubprocessError, OSError, ValueError, AssertionError) as error:
            reason += "-" + type(error).__name__
        failures += result != "PASS"
        row = [i, case, result, reason, pid, round(time.monotonic()-start, 1),
               datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), image]
        writer.writerow(row)
        summary.flush()
        print(*row, sep="\t", flush=True)
print("Scenarios:", len(scenarios), "failed:", failures, "record:", folder/"results.tsv")
sys.exit(1 if failures else 0)
PY
