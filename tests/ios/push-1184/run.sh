#!/bin/bash
# Run individual scenarios against a booted simulator. No account or backend.
set -euo pipefail
umask 077
[[ $# -ge 4 ]] || { echo "usage: bash run.sh staged/src simulator-udid proof-directory scenario..." >&2; exit 2; }
export DUAL20261225_QA_KIT="$(cd "$(dirname "$0")" && pwd -P)"
export SIMCTL="${SIMCTL:-$(xcrun --find simctl)}"
python3 -B - "$@" <<'PY'
import csv, datetime, hashlib, json, os, pathlib, plistlib, re, secrets, subprocess, sys, tempfile, time

P = pathlib.Path
src, device, output, *scenarios = sys.argv[1:]
assert __debug__
assert re.fullmatch(r'[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}', device)
available = (P(os.environ["DUAL20261225_QA_KIT"]) / "cases.txt").read_text().split()
assert len(available) == len(set(available))
assert set(scenarios) <= set(available)
assert len(scenarios)==len(set(scenarios))
assert all(re.fullmatch(r'[A-Za-z][A-Za-z0-9_-]{0,71}', case) for case in scenarios)
src = P(src).resolve(strict=True)
base = src.parent
bundle = "com.ordashtech.nuri.qa.picks1184"
stage = base / "staged.json"
record = json.loads(stage.read_bytes())
assert record["bundle"] == bundle
for rel, digest in record["kit"].items():
    assert hashlib.sha256((P(os.environ["DUAL20261225_QA_KIT"])/rel).read_bytes()).hexdigest() == digest,rel
for rel, digest in record["files"].items():
    assert hashlib.sha256((src/rel).read_bytes()).hexdigest() == digest,rel
app = base / "DD/Build/Products/Release-iphonesimulator/Alpha.app"
info = plistlib.loads((app/"Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == bundle and info["DTPlatformName"] == "iphonesimulator"
assert not (app/"embedded.mobileprovision").exists()
assert info["CFBundleVersion"] == record["build"] and int(record["build"]) == 1184

def sim(*args, timeout=240, check=True):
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

sim("install", device, app, timeout=360)
installed = P(sim("get_app_container", device, bundle, "app").stdout.strip()).resolve(strict=True)
assert sha(installed / info["CFBundleExecutable"]) == trace["executable"]
container = P(sim("get_app_container", device, bundle, "data").stdout.strip()).resolve(strict=True)
assert container.is_dir() and container.is_absolute()
failures = 0
with (folder/"results.tsv").open("x") as summary:
    writer = csv.writer(summary, delimiter="\t", lineterminator="\n")
    writer.writerow(["index", "case", "result", "reason", "pid", "elapsed_s", "utc", "image"])
    for i, case in enumerate(scenarios, 1):
        start = time.monotonic()
        tag, nonce = f"{i:02d}-{case}", secrets.token_hex(12)
        marker = container / "Documents" / f"picks1184-{nonce}.txt"
        assert not marker.exists()
        result, reason, pid, image = "FAIL", "launch", "-", "-"
        try:
            locale = ("en", "en_US") if case.endswith("EN") else (
                ("zh-Hant", "zh_TW") if case.endswith("TW") else ("zh-Hans", "zh_CN"))
            launch = sim("launch", "--terminate-running-process", device, bundle,
                         "-RouteRun", nonce, "-RouteScenario", case,
                         "-AppleLanguages", f"({locale[0]})", "-AppleLocale", locale[1])
            pid = launch.stdout.strip().rsplit(": ", 1)[-1]
            if not pid.isdigit(): raise ValueError("Missing simulator application pid")
            reason = "marker-timeout"
            deadline = time.monotonic() + 90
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
                if case.startswith("picks") and "picks=ok p01=ok" not in data:
                    reason = "missing-picks-or-p01-evidence"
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
