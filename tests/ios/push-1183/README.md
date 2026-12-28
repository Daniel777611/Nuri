# Nuri Alpha 0.4.0 (1183) recommendation and reader regression

This suite uses a booted, isolated iPhone simulator and a separate unsigned app with a synthetic account. It never signs in to an existing account. It requires Xcode and Python 3 with Pillow. Set NATIVE to the absolute path to the matching native-ios tree, UDID to the simulator ID and PYTHON to the interpreter path with Pillow. Re-stage after changing any app or test source.

## Run the checks

Use an empty working directory and a free loopback port 8766. Keep generated source, screenshots, staging manifests and logs out of Git. Run these commands in Bash from the test directory.

```sh
set -eu
WORK=$(mktemp -d)
"$PYTHON" -I -B contract.py verify
python3 -B loopback.py "$NATIVE/Alpha"
python3 -B stage.py "$NATIVE" "$WORK/src"
bash build.sh "$WORK/src"
"$PYTHON" -I -B contract.py serve > "$WORK/http.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
sleep 1
grep 'READY 127.0.0.1:8766' "$WORK/http.log"
kill -0 "$pid"
bash run.sh "$WORK/src" "$UDID" "$WORK/proof" $(cat cases.txt)
grep 'picks=ok' "$WORK"/proof/run.*/*-picks*-PASS.txt
grep 'dynamic=ok body=1000' "$WORK"/proof/run.*/*-shapeU2Snake-PASS.txt
```

The runner verifies the staged inputs, simulator binary and per-launch marker. It writes a screen capture and a PASS or FAIL result for each case under a new proof directory. Inspect each screen capture to check visual presentation. The eight recommendation cases use no HTTP server. They can also run individually after staging and building.

```sh
bash run.sh "$WORK/src" "$UDID" "$WORK/proof" $(grep '^picks' cases.txt)
```

## Recommendation cases

* Five fresh launches exercise All, Articles, Podcasts, Videos and Events with empty responses, including missing-route 404 responses. Four start without stored recommendations. Podcasts seeds a previously valid U3 episode and checks that an empty personalized feed and a missing history route cannot revive it. The reader must reject body-only, unverified and unavailable originals. The refresh case also excludes a body-only U3 from server history. Articles checks an anonymous GET to /feed/hot-topics with locale zh-CN, category all and limit 10. The editorial list must contain one HTTPS guide after dropping a duplicate and an HTTP source, while the first recommendation remains the original offline article. The All scenario verifies requests for the five recent-readable categories, including activities for Events, in the local time zone and UI locale. The suite invokes the same filter handler as the buttons on the live SwiftUI page and checks that the leading card appears. The All case also cycles through all five filters. The probes check nonblank titles, filter membership, duplicate entries and account-safe local content. They do not inject OS-level finger taps.
* The older-content case seeds yesterday’s authenticated post in the app's own history store and makes index requests fail. The matching historical detail remains available by ID. A prior video detail probe must omit the translation locale. The checks cover the date, edition, podcast eligibility, persistence of the original recommendation time and exclusion of expired, hidden or disliked cards.
* The isolation case switches between two synthetic account IDs and tokens in the same app and returns to the first account. Only the first account receives a prior post from the synthetic recent-readable route. The second account must get its own fallback without seeing that post.
* The refresh case starts with no stored IDs and an empty daily feed. A synthetic GET /feed/recent-readable supplies yesterday’s versioned article alongside invalid history records. The client must reject unmarked or withdrawn entries, mismatched IDs, conflicting editions and records without a version in both the envelope and card, show the matching podcast edition, preserve dates, and keep this fallback out of new deliveries. The next refresh replaces it with a new article. An ordinary article without a podcast script must stay out of the podcast filter.

## Preserved reader coverage

The six loopback cases exercise U1 and U2, independently bound private artwork, chapter-only editions, authorized text-only editions, history, saved content and account isolation. Five other scenarios cover local reader layouts and source validation. The dynamic probe checks reading labels, a 1,000-character four-chapter body, source binding, version mismatch, retitled cross-day repeats, saved references and private cover omission from persisted history. Separate Swift transport checks exercise six link variants and two save-state transitions.

The content and images in the test responses are synthetic. The results do not establish live generation, production freshness, real network availability, media playback on a device, or notification delivery.

## Recorded result for 0.4.0 (1183)

PASS on 2026-12-28 for all 19 scenarios using one unsigned simulator binary. Each scenario produced a result marker and a screenshot. The five category launches, a recent item reopened by ID, account changes, and a refresh from previous to current content were reviewed alongside the eleven reader checks. The tested responses were isolated fixtures. The checks on editorial links used anonymous requests and synthetic HTTPS destinations. The cold-start and refresh tests do not measure the availability of the live catalog or third-party media.
