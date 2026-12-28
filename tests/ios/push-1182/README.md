# Nuri Alpha 0.4.0 (1182) dynamic reader regression

Run these fixtures from this directory against the matching native-ios tree. Use a booted, isolated iPhone simulator, Xcode, and Python 3 with Pillow. Set NATIVE to the absolute native-ios path, UDID to the simulator ID and PYTHON to the absolute interpreter path with Pillow. Each run needs a fresh temporary directory. Do not add the staged project, logs or screenshots to Git.

## Isolated checks

The six HTTP fixtures use synthetic, local JPEGs and content. The separate Swift transport checks use a random loopback port, verify six content-link variants and exercise save and unsave transitions.

```sh
set -eu
"$PYTHON" -I -B contract.py verify
python3 -B loopback.py "$NATIVE/Alpha"
```

## Simulator

The staging script requires build 1182. It copies the source into an empty directory, disables account access, replaces network paths with fixtures, and creates a separate unsigned target with identifier `com.ordashtech.nuri.qa.dynamic1182`. Re-stage after changing any input.

```sh
set -eu
WORK=$(mktemp -d)
python3 -B stage.py "$NATIVE" "$WORK/src"
bash build.sh "$WORK/src"
"$PYTHON" -I -B contract.py serve > "$WORK/http.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
sleep 1
grep 'READY 127.0.0.1:8766' "$WORK/http.log"
kill -0 "$pid"
bash run.sh "$WORK/src" "$UDID" "$WORK/proof" $(cat cases.txt)
grep 'dynamic=ok body=1000' "$WORK"/proof/run.*/*-shapeU2Snake-PASS.txt
```

To run only the dynamic checks on an already staged and built project, run `bash run.sh "$WORK/src" "$UDID" "$WORK/proof" shapeU2Snake`. That case needs no server. The simulator runner writes an input digest, a tab-separated result summary and individual scenario markers and screenshots under a unique proof folder.

## Coverage and limits

The 11 scenarios include six HTTP cases for U1 and U2, private artwork ownership, intro-only covers, chapter-only art, valid text-only editions, history, saved content and account isolation. Five additional cases cover local reader layouts and source validation. The shapeU2Snake scenario also runs Dynamic.swift.in inside the staged reader. It decodes synthetic DTOs through the app's article decoder and calls the app's history filter. It checks a concrete title against a generic delivery label, a short guide against a deep article, 1,000 Chinese body characters across four chapters with at least three reading minutes, independent intro art, edition mismatch rejection, an unpublished article, a renamed cross-day repeat, changed text, same-day stability, a saved duplicate, an ongoing event, separate history and private cover omission from persisted metadata.

The 1,000-character probe tests display behavior, not an editorial length standard. Its synthetic text and color tiles do not establish writing or image quality. The screenshot for shapeU2Snake shows the original short layout fixture. The additional body-length and history assertions run in memory and report in its marker. No production recommendation, daily search, image model, real user session or TestFlight build is contacted. These tests cannot establish production freshness or media generation.

## Observed results for Alpha 0.4.0 (1182)

* PASS on the iOS Simulator for all 11 cases listed in cases.txt. The run uses synthetic accounts and articles. The daily reader accepts a separately bound intro cover, keeps chapter artwork in its own chapter, and accepts illustrated and text-only articles.
* PASS for the dynamic probe. The four-chapter fixture retained its paragraphs, three citations and separate summary. The 1,000-character test body showed a three-minute estimate. A legacy guide with only a synopsis did not receive the deep-read label. A changed body was eligible, a retitled repeat on the following day was suppressed, and a saved duplicate retained its own reference.
* PASS for the additional decoder checks. An exact edition matched its delivery even when the delivery lacked the body, a reused legacy ID did not inherit an unrelated picture, and five private drawing slots were accepted only for five independently bound required steps. The five-step check tests the decoder. It does not request five real illustrations.
* PASS for six local HTTP fixtures and eight transport and feedback checks.
* These tests do not verify a hosted search, real model output, third-party provider availability, notification delivery, or any change to the production database. The app only displays images associated with the supplied content. Live daily generation and delivery require the matching backend.
