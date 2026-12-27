# Nuri Alpha 0.4.0 (1181) regression checks

Use an isolated, booted iPhone simulator. Enable the software keyboard when available. All usernames, notices, article sources and responses in the fixtures are synthetic. There is no dependency on an Apple signing identity, a live push token, a user database or a paid model. Keep simulator logs, screenshots, local paths and generated builds outside version control.

Run from this folder. Set NATIVE to the native-ios directory at the corresponding source commit, UDID to a dedicated simulator and PYTHON to a Python 3 interpreter with Pillow installed.

## Notification chat and keyboard

Run the queue checks and follow the [notification UI instructions](notice-kit/README.md). Finish the UI tests before running the reader fixtures on the same simulator.

```sh
python3 -B queue/run.py "$NATIVE"
bash notice-kit/run.sh "$NATIVE" "$(mktemp -d)" "$UDID"
```

## Daily reader

```sh
python3 -B loopback.py "$NATIVE/Alpha"
"$PYTHON" -I -B contract.py verify
WORK=$(mktemp -d)
python3 -B stage.py "$NATIVE" "$WORK/src"
bash build.sh "$WORK/src"
"$PYTHON" -I -B contract.py serve > "$WORK/http.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
sleep 1
grep 'READY 127.0.0.1:8766' "$WORK/http.log" && kill -0 "$pid" &&
    bash run.sh "$WORK/src" "$UDID" "$WORK/proof" $(cat cases.txt)
```

The fixture server binds only to loopback. Private artwork is checked for its canonical path, authorization, article version and block ownership. The in-article intro and chapter frames use 338 by 251. The recommendation cover has a separate 7 by 4 crop. A chapter-only edition can have a null cover. Eligible text-only editions do not require a synthetic cover. Missing required step images must still reject the article.

## Limits

These tests measure the native client and isolated fixtures. They do not test production APNs transport, live recommendations, real customer sessions, physical devices or a particular third-party keyboard.

## Keyboard viewport checks

A headless simulator may expose a keyboard preview entirely outside the window. The system banner test reports that mode separately. For layout measurements, use the independent viewport probe below. It stages real chat and notification routing with synthetic sign-in and a test-only safe-area reservation. It records the heights of the actual composer and dismissal button in single and multiline states at each size. This fixture measures resizing, not a live Chinese input method.

```sh
VIEW=$(mktemp -d)
bash viewport.sh "$NATIVE" "$VIEW" "$UDID" build
bash viewport.sh "$NATIVE" "$VIEW" "$UDID" run
```

## Observed results for international Alpha 0.4.0 (1181)

- PASS. Three offline queue and presentation checks, including duplicate taps and account changes.
- PASS. Cold launch through a simulated system notification entered the expected chat with Back and no sheet. Dismissing the keyboard retained the three-line draft. With AI disabled, the synthetic notice opened in read-only mode without an editor.
- PASS. On the 402 by 874 point simulator, the keyboard preview was offscreen. Six separate viewport cases covered single-line and multiline composition at 0, 260 and 326 points of reserved bottom space. At each size the 44-point Done row began at the bottom of the composer and ended at the available lower edge.
- PASS. Eleven reader scenarios including six loopback HTTP cases and eight additional transport checks. Intro-only cover, chapter-only art, eligible text-only editions, block ownership, malformed inputs, saved content and history were checked with synthetic responses.
- PASS. Background notification tap through SpringBoard resumed the same process, opened the matching chat without a sheet, and retained the draft on dismissal. Back returned to the original tab. Earlier attempts encountered simulator startup and banner delays. One earlier background transition exceeded the system watchdog limit before the tap, so its subsequent relaunch was excluded from the warm result.
