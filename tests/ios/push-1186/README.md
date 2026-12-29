# Nuri Alpha 0.4.0 (1186) P01 recommendation and reader regression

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
grep 'picks=ok p01=ok' "$WORK"/proof/run.*/*-picks*-PASS.txt
grep 'dynamic=ok body=1000' "$WORK"/proof/run.*/*-shapeU2Snake-PASS.txt
```

The runner verifies the staged inputs, simulator binary and per-launch marker. It writes a screen capture and a PASS or FAIL result for each case under a new proof directory. Inspect each screen capture to check visual presentation. The eight recommendation cases use no HTTP server. They can also run individually after staging and building.

```sh
bash run.sh "$WORK/src" "$UDID" "$WORK/proof" $(grep '^picks' cases.txt)
```

## Recommendation cases

The eight P01 cases use the page’s filter handler and observe the live SwiftUI controls. They check that all five filter buttons and the two leading cards mount. Each empty category must provide at least three cards. When a single earlier or current recommendation is available it must appear first, with at least one additional card. Each selection needs exactly three topic rows. The probes check titles, IDs, category membership of the cards, and bundled artwork using UIKit. Local cards and topics must each use distinct images within their own group. The separate native gesture test exercises taps and horizontal scrolling.

* Five launches exercise All, Articles, Podcasts, Videos and Events. All cycles through all five filters, checking the five recent-readable categories with the local time zone and UI locale. Four launches start without stored recommendations. Podcasts seeds a previously valid U3 and checks that an empty personalized feed and a missing history route cannot revive it. The reader must reject body-only, unverified and unavailable originals. Videos and Podcasts also cover a missing history route.
* Articles checks an anonymous GET to /feed/hot-topics with locale zh-CN, the selected category and limit 10. After rejecting an HTTP source and removing a duplicate, one HTTPS guide must appear alongside two other topics. The first recommendation must remain the bundled conversation article. Two separate synthetic accounts save that article, reopen it from the persisted inbox, then remove it independently. The probe checks the same title, ID and artwork after a fresh read, without creating a delivery or editing the on-screen account.
* The older-content case seeds yesterday’s authenticated post in the app’s own history store and makes index requests fail. The historical detail remains available by ID. A prior video detail probe must omit the translation locale. The checks cover all five categories, the original date and edition, podcast eligibility, persistence of the original recommendation time and exclusion of expired, hidden or disliked cards.
* The isolation case switches between two synthetic accounts and returns to the first. Only the first receives a prior post from the synthetic recent-readable route. The second must see its own fallback in every category.
* The refresh case starts without stored IDs. A synthetic GET /feed/recent-readable supplies yesterday’s versioned article alongside invalid records. The client must exclude unmarked or withdrawn entries, mismatched IDs, conflicting editions, records missing both version fields and a body-only U3. It must show the matching podcast edition, preserve dates, and keep this fallback out of new deliveries. The next refresh replaces the lead with a current article. The suite revisits all five filters and checks that the ordinary article without a podcast script stays out of Podcasts.

The refresh case also covers delayed activity delivery. With an empty article and video feed, the first three bundled readings must remain in place when four active events arrive. Once a daily article arrives it takes priority and activities remain accessible. Activity-only and article-only filters stay separate.

## Preserved reader coverage

The six loopback cases exercise U1 and U2, independently bound private artwork, chapter-only editions, authorized text-only editions, history, saved content and account isolation. Five other scenarios cover local reader layouts and source validation. The dynamic probe checks reading labels, a 1,000-character four-chapter body, source binding, version mismatch, retitled cross-day repeats, saved references and private cover omission from persisted history. Separate Swift transport checks exercise six link variants and two save-state transitions.

The content and images in the test responses are synthetic. The results do not establish live generation, production freshness, real network availability, media playback on a device, or notification delivery.

## P01 results for 0.4.0 (1186)

PASS on an iPhone 17 simulator. All 19 cases in cases.txt passed on the same executable. In the delayed activity case the three original titles stayed in place with four events appended. A genuine current article from the fixture took the lead on refresh. Previous-day labels stayed on the older article only. An additional public event stayed behind the readings. This includes eight feed scenarios, six local HTTP reader scenarios and five layout and version checks. The no-history fixtures verify three initial recommendations and three topics per category. The local library checks cover 24 titles in Simplified Chinese, Traditional Chinese and English. The partial article guide case uses one accepted synthetic guide. Local picks use on-device bookmarks and do not represent server deliveries.

The visual comparison targets P01 at 402 × 874 points. The first-visit view uses a shared category layout. Date, operating-system controls and text rendering can vary. Mounted view tests use a dedicated feed root without a tab bar.

## Native gesture check

Run the following after run.sh, keeping its matching staged simulator app installed and the same simulator booted. Only the isolated QA identifier is accepted. The runner verifies the installed executable and test inputs before launching.

```sh
bash touch/run-gestures.sh "$WORK/src" "$UDID"
```

PASS in XCTest. The gesture test initially queried an offscreen button before scrolling. The corrected test scrolls to the first activity before checking whether the user can tap it. It passed on the same application binary. The XCTest flow entered the feed from Home, visited All, Articles, Podcasts, Activities and Videos. Opened a local activity and returned, opened a local animated short, tapped play, went back and tapped Home. The five tab screenshots show three full topic rows above the dock on the test device. Two detail screenshots include the activity checklist and video progress. Only test metadata and sources are published. Real provider imagery, device audio quality and other screen sizes remain outside these checks.

The HTTP U1 test also verifies the context-v2 response without an independent cover. It decodes four distinct private step images and rejects missing, expired, incorrectly assigned or promoted step images. The legacy case retains the original first-step cover. Temporary cover URLs and article source keys are excluded from the serialized bookmark.

The synthetic P01 contract test checks empty and populated responses across five filters, public art grants, duplicate links, locale, expiration and URL checks. All media and sources in the test are simulated. The U4 URL format is validated without requesting the video. The touch scenario also checks a public resource card and an illustrated topic on Articles.

The last gesture phase relaunches with four simulated activities. It checks all seven carousel titles, scrolls from the first reading to the first event, opens the Events category and switches back to All. This also exercises the production dock and filter buttons.
