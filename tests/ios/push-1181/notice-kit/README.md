# International Alpha notification and chat keyboard regression

Run this kit on a dedicated, already-booted iPhone Simulator with Xcode, Python 3, notification banners allowed. Use an empty work directory outside the checkout. No developer account, live API, real push recipient or physical device is required.

From the kit directory, set `NATIVE` to the matching checkout's `native-ios` folder and `UDID` to the simulator UUID. The following builds once and runs the three cases.

```bash
WORK=$(mktemp -d)
bash run.sh "$NATIVE" "$WORK" "$UDID" build
bash run.sh "$NATIVE" "$WORK" "$UDID" test
```

Omit the last argument for a combined build and test in a fresh directory. After building, use `Cold`, `Warm` or `NoAI` instead of `test` for a single case. Use a new work directory whenever source or test inputs change.

- **Cold** terminates the isolated app, delivers a simulated care notification using `simctl push`, and taps the SpringBoard banner.
- **Warm** repeats the banner path after pressing Home and checks the app has the same process ID before and after.
- Both require the body of the exact session returned by the synthetic notification-open request, a main-chat Back button, and no notification sheet. They check single-line and multiline input, the reserved Done row below the input, dismissal with the exact unsent draft preserved, and return to the selected Home tab.
- **NoAI** directly queues the same synthetic route at login with consent off. The read-only detail must open and close without showing an editor. Attempting the AI open endpoint fails the fixture.

The simulator bundle uses an isolated identifier. Staging removes remote packages, signing settings, update checks and provider sign-in. A local URLProtocol only serves synthetic requests. The production app delegate, notification queue, workspace, destination and chat Swift files remain byte-identical to the selected inputs. The fixture's source digests and overrides are in `staged.json`. Each scenario writes a separate `run.log` and `result.xcresult` containing screenshots, with PID evidence for banner runs. Keep the work directory and simulator artifacts local.

If the simulator reports only an offscreen keyboard preview, the test records this condition. Use the viewport probe in the parent folder for independent layout checks. This test covers simulator routing and UI. It does not verify live APNs transport, the deployed backend, on-device unlock, a production account, speech capture or TestFlight distribution.
