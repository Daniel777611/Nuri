# International Alpha 0.4.0 (1169) product photos

The previous chat UI also gated catalog pictures on external research permission. Native Alpha now resolves its ten catalog entries by validated listing identity before consulting remote-image permissions. This applies to new messages and reopened history. The original thumbnail field still matches compatibility Markdown. Price and inventory information remain separate from image availability.

## Running the tests

From this commit on the iOS branch, on macOS with Xcode selected, run

    python3 -B tests/ios/product-photos-1169/run.py native-ios/Alpha

The Swift tests use the production decoder, URL validation, permission logic and submission encoding. The runner verifies the ten asset sets, distinguishes retailer identifiers and book editions, and checks for incorrect matches across stores. It also covers absent or invalid remote photos, metadata, deduplication and preservation of prose.

For an isolated simulator build on Apple silicon, use a dedicated booted iPhone simulator.

    work="$(mktemp -d)"
    python3 -B tests/ios/product-photos-1169/stage.py native-ios "$work/src"
    (
      cd "$work/src"
      xcodebuild -quiet -project Alpha.xcodeproj -scheme Alpha -configuration Release \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/DD" \
        -skipPackageUpdates -disableAutomaticPackageResolution -jobs 2 \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=YES SWIFT_COMPILATION_MODE=wholemodule \
        SWIFT_OPTIMIZATION_LEVEL=-Onone DEBUG_INFORMATION_FORMAT=dwarf \
        COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO CODE_SIGN_ENTITLEMENTS= build
    )
    xcrun simctl install booted "$work/DD/Build/Products/Release-iphonesimulator/Alpha.app"
    xcrun simctl launch --terminate-running-process booted com.ordashtech.nuri.qa.photos1169 gates

Replace the final argument with a scenario below and wait until the reply has settled. These checks use synthetic conversations and an isolated app identity. The fixture asserts that all ten shipping images decode, rejects any external thumbnail request in the gate scenarios and discards outgoing taps.

## Source of thumbnails

The merchant thumbnails correspond to the ten listings in the Alpha product catalog at revision a99da58369f78b67e17b32a5a6e642a268ecdbac. Product photos and cover artwork belong to their respective owners. The test data contains no customer conversations. The illustrated example used for noncatalog tests is synthetic.

## Acceptance record

The offline Swift suite passed on the frozen Alpha 0.4.0 (1169) sources. All ten assets matched their listings. Regression checks for chat recovery, voice, waveform, history and feed passed.

Observed on a dedicated iOS 27.2 iPhone simulator with synthetic messages and the shipping catalog images.

- `gates` and `gatesSwipe` passed. Reopened history showed the white Toddleroo gate inline and the black Regalo gate after programmatic horizontal scrolling. External research was off.
- `gatesMissing`, `gatesNew` and `gatesOn` passed. Both product photos appeared without a remote image request when history lacked photo fields, on a new streamed response, and with research enabled. No unsupported price was added.
- `ready` and `fallback` passed. The simulated illustrated book offers displayed together with prices and availability. Repeated stream completion and HTTP fallback did not duplicate the rail.
- `historyOff` passed. For items outside the catalog, external research off preserved the explicit image link without automatic remote loading.
- `badImage` and `noImage` passed. A missing network image or HTTP 404 for an uncatalogued item kept its price and merchant link visible. The adjacent offer retained its image.

No live account, paid model, real merchant checkout, live network retrieval in the simulator or physical device installation was used for these tests. Unknown listings still require a supported image URL and permission for automatic remote loading.
