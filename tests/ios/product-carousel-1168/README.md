# Nuri Alpha 0.4.0 (1168) chat product cards

This release changes international Alpha's main chat. Product cards appear beneath any accompanying reply. Swipe between retailers, compare the reported currency, price and stock, and tap a card to open the listing. A price belongs to the observation time shown. A new request can return different offers.

## Run the Swift checks

From this commit on the iOS branch, run the following on macOS with Xcode selected.

    python3 -B tests/ios/product-carousel-1168/run.py native-ios/Alpha

The runner compiles the product, message and submission code with temporary synthetic data. It checks the exact English and Chinese catalog blocks, unrelated prose and links, invalid inputs, duplicate listings, price precision, availability, historical dates, best-price eligibility, privacy settings and account-safe request encoding.

## Reproduce the simulator views

Use a dedicated booted iPhone simulator. The following commands build an unsigned simulator copy with local responses, synthetic drawings and test-only account state. The mock URL protocol rejects unexpected image URLs and authorization headers on image requests. Sign-in, update checks and outgoing taps are disabled for these experiments.

    root="$(pwd)"
    work="$(mktemp -d)"
    python3 -B tests/ios/product-carousel-1168/stage.py native-ios "$work/src"
    cd "$work/src"
    xcodebuild -quiet -project Alpha.xcodeproj -scheme Alpha -configuration Release \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/DD" \
      -skipPackageUpdates -disableAutomaticPackageResolution -jobs 2 \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES SWIFT_COMPILATION_MODE=wholemodule \
      SWIFT_OPTIMIZATION_LEVEL=-Onone DEBUG_INFORMATION_FORMAT=dwarf \
      COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO CODE_SIGN_ENTITLEMENTS= build
    xcrun simctl install booted "$work/DD/Build/Products/Release-iphonesimulator/Alpha.app"
    xcrun simctl launch --terminate-running-process booted com.ordashtech.nuri.qa.rail1222 ready
    cd "$root"

Change the last launch argument to inspect individual states. Wait for the assistant reply and images before comparing. The swipe case moves the real horizontal scroll view programmatically. The sample prices, stores, art and titles are fixtures.

## Acceptance record

The frozen source passed the product checks and the existing regression suites for chat recovery, retry identity, conversation continuation, waveform, single voice and recommendation history. Update prompt checks passed for older, current and newer builds, mismatched app identity, unsupported systems and expired entries.

The two sample retailer image addresses in the catalog returned HTTP 200. A separate macOS check using the same URL validation, image fetch and ImageIO decoder produced two 573 × 573 images. No merchant assets or live chat data are included in this test kit.

The simulator showed one horizontal row beneath the answer for `ready`, and the second retailer at the leading edge after `swipe`. The `catalog` reply contained two cards with store links, with no duplicate Markdown, empty answer bubble, invented price or stock. The `history` case kept the original price and timestamp. In `historyOff`, old prices remained visible and the picture slots offered manual links. No automatic image requests were observed under the disabled setting.

With an invalid image response (`badImage`) or missing image field (`noImage`), the row kept its size, price, stock and listing while the neighboring image still loaded. Duplicate terminal events in `ready`, direct JSON in `http`, and a stream endpoint returning 405 in `fallback` each produced one set of cards. Fallback reused the original client message ID. The `unavailable` case showed a search failure message and no products.

The `empty` case displayed the empty result message. With external research disabled, `off` omitted the request flag and showed a plain answer. These 12 simulator cases used an isolated app on iOS 27.2. No real account, paid chat request, purchase, device install, browser checkout, live price guarantee, or manual touch gesture was tested.
