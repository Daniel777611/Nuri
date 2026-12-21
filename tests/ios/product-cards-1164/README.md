# Nuri Alpha 0.4.0 (1164) · Product cards in main chat

This change declares product lookup support on ordinary text turns when the current user has consented to AI, conversation history and public research. The service decides whether to search. The client checks privacy again before a retry, keeps the turn ID, and never saves the search flag in a draft.

## Repeat the offline checks

From the root of the iOS branch on macOS with Xcode, run

    python3 tests/ios/product-cards-1164/run.py native-ios/Alpha

The command exercises the application’s Swift models with synthetic offers, invalid links, missing images, missing prices, repeated offers, privacy combinations and restored drafts. It also checks the main-chat eligibility conditions and isolated image transport in source.

## Reproduce the simulator scenarios

On a Mac with an iOS simulator, create an isolated copy in a new directory outside the source tree.

    scratch=$(mktemp -d)
    python3 tests/ios/product-cards-1164/stage.py native-ios "$scratch/fixture"
    xcodebuild -project "$scratch/fixture/Alpha.xcodeproj" -scheme Alpha -configuration Release -destination 'generic/platform=iOS Simulator' -derivedDataPath "$scratch/dd" CODE_SIGNING_ALLOWED=NO build
    xcrun simctl install booted "$scratch/dd/Build/Products/Release-iphonesimulator/Alpha.app"
    xcrun simctl launch booted com.ordashtech.nuri.qa.product1221

The top right arrow advances the synthetic conversations. For automation, use a separate iOS UI testing target with no target application. Name the test bundle Acceptance, replace its test file with Acceptance.swift.in renamed to Acceptance.swift, and run on the same simulator. The QA copy replaces sign-in, updates, the app entry, the protected draft store, and network responses. It keeps the production card UI, permission checks, turn encoding, HTTP, SSE and history handling. Synthetic retailer URLs are for parsing only. The automated suite checks the hit targets without visiting retailers.

## Limits

No production accounts, network search, live retailer requests, paid AI calls, device microphone, push delivery or physical iPhone installation are exercised here. This test does not verify prices, stock, merchant page contents or server intent classification.

## Observed results

The final iOS Simulator run passed all 19 scenarios on an iPhone 18 Pro simulator with iOS 27.2. The same process switched between synthetic conversations and accounts. Ten screenshots were inspected. No image was fetched for the history case with search disabled.

- Streaming completion with repeated messages, reopening history, HTTP JSON on the stream route, and HTTP fallback after a rejected stream each produced one set of cards.
- A second account, disabled public research, disabled history, a failed privacy read, absent local consent, AI disabled and reopening with research disabled each respected the applicable privacy gates.
- A failed message retried with its original ID. Turning off search before retry removed the capability flag.
- Links without pictures, failed image loading, no results and service unavailability all retained usable chat. Images came from the synthetic responses. Invalid destinations had no link action. Missing prices stayed absent.
- Photo uploads and ordinary non-product replies remained outside the product display flow.

The existing dictation waveform, single voice, feed deduplication and history checks also passed. The separate UI runner is only for synthetic data. This run made no product purchases or external requests.
