# Nuri Alpha 0.4.0 (1188) P01 recommendation and reader regression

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
* Articles checks an anonymous GET to /feed/hot-topics with locale zh-CN, the selected category and a request limit of 20. After rejecting an HTTP source and removing a duplicate, one HTTPS guide must appear alongside two other topics. The first recommendation must remain the bundled conversation article. Two separate synthetic accounts save that article, reopen it from the persisted inbox, then remove it independently. The probe checks the same title, ID and artwork after a fresh read, without creating a delivery or editing the on-screen account.
* The older-content case seeds yesterday’s authenticated post in the app’s own history store and makes index requests fail. The historical detail remains available by ID. A prior video detail probe must omit the translation locale. The checks cover all five categories, the original date and edition, podcast eligibility, persistence of the original recommendation time and exclusion of expired, hidden or disliked cards.
* The isolation case switches between two synthetic accounts and returns to the first. Only the first receives a prior post from the synthetic recent-readable route. The second must see its own fallback in every category.
* The refresh case starts without stored IDs. A synthetic GET /feed/recent-readable supplies yesterday’s versioned article alongside invalid records. The client must exclude unmarked or withdrawn entries, mismatched IDs, conflicting editions, records missing both version fields and a body-only U3. It must show the matching podcast edition, preserve dates, and keep this fallback out of new deliveries. The next refresh replaces the lead with a current article. The suite revisits all five filters and checks that the ordinary article without a podcast script stays out of Podcasts.

The refresh case also covers delayed activity delivery. With an empty article and video feed, the first three bundled readings must remain in place when four active events arrive. Once a daily article arrives it takes priority and activities remain accessible. Activity-only and article-only filters stay separate.

The same refresh test injects five authenticated articles from yesterday and then seven personalized articles. It checks the full ordered IDs and mounted cards on both All and Articles, keeps earlier days out of new delivery history and confirms a second synthetic account remains empty. Four additional public activity links are decoded and tested alongside the four native events. These are controlled responses from the test transport. They check the client independently of how many cards a live server chooses to return.

## Preserved reader coverage

The six loopback cases exercise U1 and U2, independently bound private artwork, chapter-only editions, authorized text-only editions, history, saved content and account isolation. Five other scenarios cover local reader layouts and source validation. The dynamic probe checks reading labels, a 1,000-character four-chapter body, source binding, version mismatch, retitled cross-day repeats, saved references and private cover omission from persisted history. Separate Swift transport checks exercise six link variants and two save-state transitions.

The content and images in the test responses are synthetic. The results do not establish live generation, production freshness, real network availability, media playback on a device, or notification delivery.

## P01 results for 0.4.0 (1188)

PASS on the iPhone 17 simulator. All 19 scenarios passed on the same 1188 executable. The All and Articles views displayed five eligible historical articles and seven individual personalized cards in response order in separate synthetic rounds. Four delayed activities stayed accessible alongside the original reading cards. A current article moved to the front when available. The test also confirmed that four public event links follow the reading cards and native events. Eight local Swift transport checks passed. Synthetic results establish what the client displays when given those records. The live server may supply fewer records.

The visual comparison targets P01 at 402 × 874 points. The first-visit view uses a shared category layout. Date, operating-system controls and text rendering can vary. Mounted view tests use a dedicated feed root without a tab bar.

## Native gesture check

Run the following after run.sh, keeping its matching staged simulator app installed and the same simulator booted. Only the isolated QA identifier is accepted. The runner verifies the installed executable and test inputs before launching.

```sh
bash touch/run-gestures.sh "$WORK/src" "$UDID"
```

PASS in XCTest on the same app. The test exercised all five filters, opened a local activity and a short video, started playback and returned to the feed. It then checked the mixed carousel and the switch between All and Activities. Real accounts, live AI image generation, physical devices and end-to-end production delivery were outside these checks.

The HTTP U1 test also verifies the context-v2 response without an independent cover. It decodes four distinct private step images and rejects missing, expired, incorrectly assigned or promoted step images. The legacy case retains the original first-step cover. Temporary cover URLs and article source keys are excluded from the serialized bookmark.

The synthetic P01 contract test checks empty and populated responses across five filters, public art grants, duplicate links, locale, expiration and URL checks. No external source is fetched by the test. The bundled reading library checks the real citation metadata offline. The U4 URL format is validated without requesting the video. The touch scenario also checks a public resource card and an illustrated topic on Articles.

The last gesture phase relaunches with four simulated activities. It checks the first eight carousel titles including a listening card after the four events, scrolls from the first reading to the first event, opens the Events category and switches back to All. This also exercises the production dock and filter buttons.

## Edition checks

The cold launch probe validates sources and inline artwork for six readings and eight topic briefs in three locales. It checks the adaptation credits on 18 additional on-device activities, animations and listening selections. The two known legacy articles use individually bound illustration IDs. A changed step list must not inherit those images. The gesture test opens a bibliography and a full-screen figure, closes each, and returns to the feed.

The scene-v1 probe uses simulated responses for two five-part editions with 12 private JPEGs. It verifies distinct cover and body slots, per-block citations, caption and AI disclosure, and rejection of 28 malformed variants. This exercises the client contract only. It does not establish backend deployment, live inference quality or permissions for another publication.
