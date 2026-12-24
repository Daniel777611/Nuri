# Nuri Alpha 0.4.0 (1173) · Home recommendations

Only the international Alpha home carousel and its route to the existing reader are in scope. No change to notification scheduling, delivery, or the other app channels. All fixtures use synthetic users in a separate unsigned simulator bundle. No customer records, push delivery, server-side generation, production sign-in, or on-device installation were tested.

## Reproduce

Use macOS with Xcode, a booted iOS Simulator and Python 3. Set SIMULATOR_UDID to the test simulator. Run the following in Bash from the repository root. The runner installs a separate fixture app and replaces any previous copy of that fixture app on this simulator.

~~~bash
set -euo pipefail
kit="$PWD/tests/ios/home-1173"
out="$(mktemp -d)"
python3 -B "$kit/calendar.py" "$PWD/native-ios"
python3 -B "$kit/stage.py" "$PWD/native-ios" "$out/src"
bash "$kit/build.sh" "$out/src"
bash "$kit/run.sh" "$out/src" "$SIMULATOR_UDID" "$out/proof" $(cat "$kit/cases.txt")
~~~

The staged target replaces sign-in and remote I/O with deterministic responses, disables remote artwork, and adds observations to the shipping workspace and reader. Requests outside the fixture routes fail closed. Each scenario starts with a new local account. Keep generated screenshots, build logs and the proof directory local. A missing or mismatched run marker is a failure. Verify the title and source line on the captured home card, and match the article and date on the two reader captures.

## Assertions

- Today takes precedence. An empty, pending or unavailable daily response can recover yesterday's eligible card. The opened reader must match the card ID, title, article body and original date.
- A second refresh without notifications must revalidate yesterday's known ID. Switching accounts must never query or show another account's stored card. Disabled and no-consent scenarios must not show it.
- Ignore older deliveries, mismatched IDs and dates, withdrawn or disabled details. With no usable daily post, exercise a real personalized-feed response shape independently of notification history.
- Recover yesterday's video and learning cards, including a follow-up notification. A learning-card preview must not trigger a detail request that records delivery. Keep refreshing today after a fallback service error, and skip an individual failed yesterday lookup.
- Civil dates cover both DST transitions, the repeated day around fall-back, a year boundary in two time zones and leap day.

A never-seen card whose ID is absent from the account's local history and the delivered notification list cannot be retrieved by date using the current daily endpoints. The carousel can offer another eligible recommendation, or a link to browse the feed when there are no results. Synthetic verification does not identify why a particular account received an empty response.

## Results on 2026-12-24

PASS for all 23 synthetic scenarios on iOS Simulator 27.2. All six calendar cases passed separately. The initial launch requested the daily article once. While generation was pending the previous article was visible, followed by the new one. Both daily readers matched the expected dates, titles and content. The offline service failures did not prevent the next valid response.

| Simulator scenario | Result |
| --- | --- |
| today | PASS |
| yesterday | PASS |
| yesterdayDetail | PASS |
| todayDetail | PASS |
| pendingReady | PASS |
| refresh | PASS |
| repeatEmpty | PASS |
| switchOwner | PASS |
| olderOnly | PASS |
| disabled | PASS |
| unavailable | PASS |
| noConsent | PASS |
| withdrawn | PASS |
| personal | PASS |
| wrongDay | PASS |
| wrongID | PASS |
| yesterdayDisabled | PASS |
| repeatDisabled | PASS |
| yesterdayVideo | PASS |
| yesterdayLearning | PASS |
| yesterdayFollowUp | PASS |
| pending503 | PASS |
| secondAfter503 | PASS |
