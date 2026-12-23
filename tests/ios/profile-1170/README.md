# Nuri Alpha 0.4.0 (1170) profile and interaction regression

Run these commands from the repository root on a Mac with Xcode, an installed iOS simulator runtime and Python 3. Use a dedicated booted simulator. Supply its identifier in SIMULATOR_UDID. Leave the work directory outside the checkout.

```bash
set -euo pipefail
kit=tests/ios/profile-1170
work="$(mktemp -d)"
python3 -B "$kit/stage.py" native-ios "$work/src"
bash "$kit/build.sh" "$work/src"
bash "$kit/run.sh" "$work/src" "${SIMULATOR_UDID:?Provide a booted iOS simulator}" "$work/proof" suite
bash "$kit/bottle.sh" native-ios
```

To collect images for individual states, replace `suite` with space-separated names from `scenes.txt`. Each invocation writes its own proof directory. The suite mounts a fresh SwiftUI hierarchy per case. It captures the final screen and a list of passed checks. Individual runs capture one screen each. The dedicated simulator app uses a separate bundle ID. The scripts leave the normal app installed and do not publish builds.

The staging tool copies the app and project, records input hashes, removes signing and provider dependencies, replaces the entry point and isolates session, onboarding and transport fixtures. Swift test extensions call the view actions with synthetic input. A private URLProtocol checks request paths and supplies synthetic responses. No live user, credentials, remote database or model service is needed. Do not ship the staged target.

## Coverage

- Personal and family changes, child creation and editing, birth and expected dates, returning to an empty profile, unsupported methods, timeout after a successful write, explicit rejection, conflicting edits, wrong ownership and account changes.
- Community controls and public profile, protected family memory entries, account and privacy screens, avatar handling, language screens and composer states.
- First-run setup with missing data, explicit deferral, rejected writes, lost responses and multiple children.
- A separate Swift check for bottle ownership, receipts, visible ages, selection limits and partial results.

The checks cover client behavior against controlled responses. They cannot certify live persistence after sign-out, system permission dialogs, physical microphones or pixel equality on all device sizes. No push delivery is exercised.

## Results

PASS for all 79 simulator cases listed in `results.tsv`. The separate bottle model checks also passed.
