# Nuri Alpha 0.4.0 (1165) · Main chat recovery

A failed or cancelled main-chat message keeps its original request ID and attachments. The text field, photo picker, recording button and live voice become available again. A manual retry rechecks permissions and leaves a separate draft intact. The client checks recent history for a missing receipt without sending another prompt. A completed stream no longer needs a clean transport shutdown.

## Repeat the offline checks

On macOS with Xcode installed, run the following from the root of the iOS branch.

```sh
python3 tests/ios/chat-recovery-1165/run.py native-ios/Alpha
```

The runner extracts turn storage, message decoding, receipt matching, timeline rendering order and request encoding from the selected source. It compiles those sections with a temporary directory and a stand-in for the legacy keychain. It uses synthetic inputs without network access. The UI and transport integration checks in the runner check source wiring. They do not drive a simulator.

## Regression scope

- Confirmed independent retries across multiple questions, large photo payloads, account and session isolation, and removal of one item without clearing another.
- Checked deterministic history identifiers, user-only history, in-progress, blank and conflicting replies, an explicit client ID and an unrelated answer to the same text.
- Repeated the offline product-card, recording waveform, voice-selection and feed history suites.

## Simulator results

All ten synthetic scenarios passed on an iPhone 18 Pro simulator. The isolated app used a local URL protocol, test credentials and a memory-only substitute for the old single-slot keychain. New retry files used the simulator app container. The simulator recorded the following behavior.

| Scenario | Observed result |
| --- | --- |
| 503 on first question | Composer, recording, live voice and photo controls enabled. A new message succeeded. Retrying the original preserved a third draft. |
| Legacy draft | Retry appeared without blocking input. |
| Different account | No retry from the first account appeared. |
| Return to first account | The migrated turn remained available and a manual retry succeeded. |
| Interrupted stream with stored answer | A history read recovered the answer without another submission. |
| Empty completion | Retry remained available and could be dismissed locally. |
| Two failures | Two independent retries remained available after a 503 followed by a 409. |
| Error after valid completion | The answer stayed visible without a false retry. |
| Interrupted stream with user row only | A single unanswered question remained visible. |
| Stop during a stalled request | The controls unlocked and a new message succeeded. |

## Limitations

The harness does not access customer messages or contact a live model. No physical device, real microphone, actual keychain upgrade or production outage was used. An interrupted request can be recovered automatically only if a matching completed reply is available in the fetched history. Otherwise the question remains available for a manual retry.
