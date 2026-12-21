# Nuri Alpha 0.4.0 (1167) · Chat continuation

Main chat accepts a follow-up draft while a reply is being generated. Stop immediately releases the send controls and preserves the draft. If the server remains connected but stops producing useful text, 75 seconds of inactivity or a total of 180 seconds ends the wait. A retry uses the original message ID. A separate attempt ID prevents a late callback from cancelling a later request. No prompt is automatically resubmitted.

Settings shows the installed Alpha version and build from the bundle and opens the existing Alpha TestFlight listing.

## Repeat the offline checks

From the root of the iOS branch on macOS with Xcode installed, run

```sh
python3 tests/ios/chat-continuation-1167/run.py native-ios/Alpha
```

The runner compiles the production deadline, timeline, correlation, request encoding, decoding and protected retry-store code with temporary storage. Legacy keychain operations use a test double. The script also checks the source wiring for the editor, request completion and TestFlight link. These checks are independent of the simulator run.


## Results and limits

Alpha 0.4.0 (1167) redistributes the SwiftUI client from 1166 to the original internal and external TestFlight groups. The two build settings for the project version changed. All Swift files and resources match the tested 1166 source byte for byte.

The chat suite above passed on the 1167 inputs. The separate product, waveform, voice, feed and history regression suites passed too. A synthetic feed for 1167 triggered one update prompt for earlier supported builds and none on 1167, newer builds, unrelated apps or expired releases.

The simulator target compiled for 1167. The 12 interactive cases passed on 1166. They were not rerun on 1167 before the source freeze because the updated Xcode required newer simulator components. No physical-device install, real account, live AI call or production notification was tested.
