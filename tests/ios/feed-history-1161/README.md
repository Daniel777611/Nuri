# Alpha 0.4.0 (1161) feed and notification history

This update targets only the existing international iOS Alpha internal TestFlight group. The comparison build was 0.4.0 (1160).

## Run the offline checks

From the repository root on macOS with Xcode and Python 3 installed, run

```sh
python3 tests/ios/feed-history-1161/run.py native-ios/Alpha
```

The runner compiles the production projection, history, bookmark and delivery code with synthetic inputs and a fake transport. It does not require a developer account, network access or an installed app. Compilation uses a temporary directory. A source boundary change fails the runner explicitly.

## Verified on the frozen inputs

The 50 existing shelf, playback and activity assertions and 14 feed assertions passed. The request checks also passed for old combined care and post alerts, partial failure, retry, expired credentials and offline failure. A missing detail never creates a new article.

## Simulator acceptance

On iOS 27.2 an isolated app used the same feed source and local JSON fixtures. Account, transport and update checks were isolated for the run.

| Check | Observed |
| --- | --- |
| Same text under two titles, plus a different article on the same topic | One saved representative and one distinct article remained after pull to refresh. |
| 18 delivery IDs across three local dates, a repeated ID and a conversation-only alert | All 18 distinct delivery IDs were retained. The conversation did not become an article. |
| Recent recommendations | The initial page showed up to 12 entries. Show more exposed the legacy article and the final entry. |
| Relaunch, saved item and delivery history | The saved item retained its feedback key. Today and Yesterday both included a delivery of the same story. |
| Request context | The parent feed request identifier was retained with the recommendations. |

## Boundaries

The service returns one window of up to 100 notifications. Paging is local and delivery history uses 15 local calendar days. The first-seen cache can supply additional recent recommendations without fabricating delivery dates. Missing server records, ordinary conversations without an article and inaccessible targets cannot be reconstructed. Content comparison uses visible text and source clues and cannot reliably detect arbitrary paraphrases.

No live account data, remote content delivery, actual push notifications, on-device physical testing, external testing or store review were used for these checks.
