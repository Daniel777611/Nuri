# Nuri Alpha 0.4.0 (1163) · live dictation waveform

This international Alpha update restores the scrolling microphone level in the main Nuri composer and the push follow-up composer. The live-call control and playback voice have not changed. The waveform uses the existing recorder and only keeps 32 loudness samples in view state.

## Run locally

On macOS with Xcode and Python 3, run this command from the root of the iOS snapshot.

    python3 tests/ios/dictation-waveform-1163/run.py native-ios/Alpha

The test executes the production Swift trace with synthetic decibel values and checks the recorder and two composer connections in source. No microphone, sign-in, service access, files from real users or credentials are needed.

## Checks

- The production trace passed checks for a 70 ms sample interval, silence, louder speech, clipping, rejection of invalid readings, movement of earlier samples, reset, a bounded 32-sample history and non-overlapping geometry at nine widths.
- The source checks cover metering before recording, reading channel zero, cancellation on leaving the app and the two entry points.
- The iOS 27.2 simulator UI test passed with an isolated app, a synthetic recorder and offline transcription. It exercised recording, cancellation, recording again, stopping into the editor, silence and recording in a push follow-up. Send was checked for hit testing only.
- The test used the same trace, drawing code and recording controls as the frozen build. All four recorded screenshots had 32 distinct bars. Two synthetic speech frames showed different traces. The silence frame had equal bar heights. Dismissing recording restored the normal editor. The previous single-voice regression also passed.

## Limits

The simulator did not access a live microphone or backend. Hardware input levels, real speech recognition, interruptions during a call and message delivery were not tested on an iPhone.
