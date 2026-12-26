"""Verify U1 and U2 gestures without treating an empty summary index as success."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

if not __debug__ or len(sys.argv) != 2:
    raise SystemExit("Use python3 -B verify-results.py gesture-results-directory")
out = Path(sys.argv[1])
summary = json.loads((out / "summary.json").read_bytes())
log = (out / "test.log").read_text()
xc = out / "result.xcresult"
labels = {"u1-reader", "u1-step", "u1-sources", "u1-all",
          "u2-reader", "u2-sources", "u2-collapsed", "u2-reopened"}
assert "** TEST SUCCEEDED **" in log and "Executed 2 tests, with 0 failures" in log
assert all(f"Test Case '-[RouteGestures.RouteGestures testU{i}]' passed" in log for i in [1, 2])
assert not summary["failedTests"] and not summary["skippedTests"]
report = {"passed": 2, "failed": 0, "skipped": 0, "export": summary["result"]}
if summary["result"] == "Passed":
    assert summary["passedTests"] == summary["totalTestCount"] == 2
    folder = out / "attachments"
    entries = json.loads((folder / "manifest.json").read_text())
    photos = {item["suggestedHumanReadableName"]: folder / item["exportedFileName"]
              for case in entries for item in case["attachments"]
              if item["suggestedHumanReadableName"].lower().endswith((".png", ".jpg", ".jpeg", ".heic"))}
    files = []
    for label in sorted(labels):
        match = [v for k, v in photos.items() if k.startswith(label)]
        assert len(match) == 1 and match[0].stat().st_size > 1024
        files.append(match[0])
    report["source"] = "summary and named cases"
else:
    assert summary["result"] == "unknown" and summary["totalTestCount"] == summary["passedTests"] == 0
    obj = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "object", "--legacy", "--path", str(xc), "--format", "json"]))
    action, = obj["actions"]["_values"]
    result = action["actionResult"]
    assert result["status"]["_value"] == "succeeded"
    for metric in [obj["metrics"], result["metrics"]]:
        assert [int(metric[key]["_value"]) for key in (
            "testsCount", "testsFailedCount", "testsSkippedCount", "errorCount")] == [2, 0, 0, 0]
    names = re.findall(r"Added attachment named '(.+?)'", log)
    assert len(names) == len(labels) and set(names) == labels
    files = []
    for file in (xc / "Data").glob("data.*"):
        with file.open("rb") as stream:
            if stream.read(8) == bytes.fromhex("89504e470d0a1a0a"):
                files.append(file)
    report["source"] = "result object, action metrics and named cases"
report["image_sha256"] = sorted({hashlib.sha256(f.read_bytes()).hexdigest() for f in files})
report["images"] = len(report["image_sha256"])
report["missing_separate_images"] = max(0, len(labels) - report["images"])
assert report["images"] > 0
print(json.dumps(report, sort_keys=True, indent=2))
