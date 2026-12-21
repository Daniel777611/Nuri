# Nuri Alpha 0.4.0 (1162) · one Nuri voice

The international Alpha settings page keeps the original gentle voice and its preview control. The app ignores previous voice preferences at startup, including accounts that never reopen settings. No data migration or server configuration change is required.

## Repeat the offline check

From the root of this iOS snapshot on macOS with Xcode and Python 3, run

    python3 tests/ios/voice-only-1162/run.py native-ios/Alpha

The check compiles the production voice model, preview and narration payload types, and call offer in a temporary Swift program. It also checks the selected voice, preview consent, chat audio query, player, collection playback and prefetch wiring in source. It uses synthetic strings and makes no network requests.

## Observations

- Swift confirmed a single voice ID, rejected all three removed IDs and verified the original simplified Chinese, traditional Chinese and English labels. All nine combinations of the three languages and three payload types encoded the expected voice and locale.
- The iOS 27.2 simulator UI test passed with three legacy preferences supplied as launch defaults. Simplified Chinese, traditional Chinese and English each showed one selected gentle voice and one preview control. The other three rows were absent. In simplified Chinese the test started and stopped the preview, returned to Settings and reopened the page. In traditional Chinese the preview was disabled when AI was off.
- The simulator used a separate offline configuration with a synthetic account, direct initial navigation to the production settings page and a silent WAV fixture. The first test run tried to tap Stop after this sample ended. The successful rerun used the stable preview button and asserted its changed label immediately after each tap. The app source stayed the same for both runs.

## Limits

No real accounts, production audio, microphone capture, physical iPhone listening tests or live calls were used. Audio quality and server-side synthesis were not evaluated. The existing on-device speech fallback depends on the voices installed for each language.
