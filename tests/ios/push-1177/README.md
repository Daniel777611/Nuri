# Nuri Alpha 0.4.0 (1177) push reader regression

This kit stages a separate unsigned iOS Simulator target with synthetic home cards, local artwork, an isolated account and an offline transport. The app target does not include these fixtures. Use the native-ios directory from the same iOS commit on a Mac with Xcode and a booted iPhone simulator.

Run these commands from the repository root, with SIMULATOR_UDID set to the target device identifier. Keep the work directory outside the checkout.

```sh
set -eu
kit="$PWD/tests/ios/push-1177"
work="$(mktemp -d)"
python3 -B "$kit/stage.py" "$PWD/native-ios" "$work/src"
bash "$kit/build.sh" "$work/src"
bash "$kit/run.sh" "$work/src" "$SIMULATOR_UDID" "$work/proof" $(cat "$kit/cases.txt")
bash "$kit/touch/run-gestures.sh" "$work/src" "$SIMULATOR_UDID"
```

## Checks

- u1 and u1Snake check the short read, introduction, linked steps, ordered images, captions, crop coordinates and source counts. An alias with a tracking parameter must merge with its original. Two references to distinct passages of one original must keep both notes.
- u2 and u2Snake check the long read, grouped chapter paragraphs, optional cover, independent closing summary, source targets and spoken order.
- quickTip and experience check a text-only tip and a single-source experience.
- u1Legacy and u2Legacy exercise existing Alpha response shapes and source-level links.
- The reader also mutates valid examples to check draft, evidence, asset and publication failures. The controls verify that these mutations reach the article mapper.
- testU1 and testU2 tap from Home into the reader. They inspect article and paragraph sources, cycle through the step gallery, and close and reopen a two-paragraph chapter.

## Scope

Local fixtures exercise the real reader in the staged simulator app. These tests do not contact live accounts, check external publishers, validate production generation or editorial review, play paid audio, or prove image availability on the live CDN. The shipping target is signed separately. Verify true editorial content and device-specific appearance on TestFlight.

## Observed on the iPhone simulator

- PASS for all eight state scenarios. The two legacy cases opened through the home card without a migration. The synthetic invalid versions, citations and display permissions were rejected.
- PASS for testU1 and testU2 on the same app binary. The first runner stopped at an accessibility hit-testing heuristic. The rerun tapped the visible control centers and verified the resulting sheets and chapter state. All eight interaction screenshots were inspected.
- The article had three distinct originals, and the first step linked to two. The gallery cycled from 1 to 3 to 1 to 2 with matching descriptions. Collapsing chapter one removed both paragraphs and kept chapter two. Expanding restored both paragraphs and their references.
- iOS 15 uses a separate line for the source capsule. The inline layout and screen interaction checks here used a newer simulator.
