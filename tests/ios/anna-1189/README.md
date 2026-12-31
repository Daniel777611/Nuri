# Nuri Alpha 0.4.0 (1189) voice regression

This is an isolated iOS Simulator test project generator. Use a disposable simulator. It writes only synthetic preferences in the QA app. No microphone, production login, external speech or user records are needed. The player sees short PCM test impulses, not a person's voice.

## Reproduce

Use macOS with Xcode, an installed iOS simulator, and Python 3. From the repository root set SIMULATOR_UDID to the dedicated test device. Use a fresh output directory.

```bash
kit="$PWD/tests/ios/anna-1189"
out="$(mktemp -d)"
python3 -B "$kit/stage.py" "$PWD/native-ios" "$out/src"
bash "$kit/build.sh" "$out/src"
bash "$kit/run.sh" "$SIMULATOR_UDID" "$out"
cp "$out/results.txt" "$out/first.txt"
xcrun simctl terminate "$SIMULATOR_UDID" com.ordashtech.nuri.qa.anna1189
bash "$kit/run.sh" "$SIMULATOR_UDID" "$out"
cmp "$out/first.txt" "$out/results.txt"
grep -c '^PASS ' "$out/results.txt"
```

The staging step replaces the app entry point, sign-in, credential storage and transport in a separate project, with an isolated bundle ID. It appends the test adapters to the same Swift source files as their private targets. It records the SHA-256 hashes of the input, test templates and generated project. The Release build uses the scheme's own optimization settings.

## Observations

The optimized test app completed two full, independent launches with 79 PASS lines and COMPLETE each. All four local WebKit pages per launch signaled readiness before negotiation. The longest page setup took 11.509 seconds. The first attempt during simulator startup timed out at the initial consent alert. Its result is excluded. Both complete runs started in fresh processes on the same booted simulator and used the same binary. No partial results were merged.

Checks cover AI permission and separate provider disclosure, opt-out, preview, main and branch replies, simulated calls, interruptions, stale playback rejection, reauthorization, return to the previous account, legacy behavior, offline replay rejection, pinned 123-part article and 150-part podcast, voice and edition mismatches, early preview and full-file handoff, pause, seek, rate, end and replay. Revocation invalidates access immediately. The test waits separately for the matching transport cancellation. Headphone disconnection is a simulated audio-route event.

The iPhone Release build compiled unsigned. The simulator uses a local HTML document and synthetic responses. These checks do not verify live authentication, actual provider voice, acoustic quality, physical audio routing or TestFlight availability.
