# Nuri Alpha 0.4.0 (1166) · Chat continuation

Main chat accepts a follow-up draft while a reply is being generated. Stop immediately releases the send controls and preserves the draft. If the server remains connected but stops producing useful text, 75 seconds of inactivity or a total of 180 seconds ends the wait. A retry uses the original message ID. A separate attempt ID prevents a late callback from cancelling a later request. No prompt is automatically resubmitted.

Settings shows the installed Alpha version and build from the bundle and opens the existing Alpha TestFlight listing.

## Repeat the offline checks

From the root of the iOS branch on macOS with Xcode installed, run

```sh
python3 tests/ios/chat-continuation-1166/run.py native-ios/Alpha
```

The runner compiles the production deadline, timeline, correlation, request encoding, decoding and protected retry-store code with temporary storage. Legacy keychain operations use a test double. The script also checks the source wiring for the editor, request completion and TestFlight link. These checks are independent of the simulator run.

## Scope

Only synthetic questions, responses and photos were used. No physical device, actual account migration, real microphone input, paid model, live push or external TestFlight link launch was used in these tests. The tests cannot establish why any specific live request failed or which build an individual phone installed.

## Results

The offline checks passed. The simulator acceptance run also passed all 12 scenarios, including a repeated failed question after an answer, a retry while retaining a separate draft, history reconciliation, stopping during an active reply, a connection that sent only keepalives for the full idle timeout, sending again afterwards and checking the installed version.
