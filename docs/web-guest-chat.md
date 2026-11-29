# Web guest chat

Only the existing Nuri Web app gains a guest entry. The native app and existing login, registration, Google OAuth and onboarding behavior stay as before.

- The guest skips onboarding and lands in Nuri's normal home layout with its room, mascot, editorial recommendation examples and the Home/Chat bar. The profile and notification preview use guest routes, not account or personalized feed requests. Recommendations can start a real chat. Login remains necessary for personalized notifications, uploads, and voice.
- The public web follows the App Store production feature policy: no prerelease Community features, even for signed-in users. Old Community links return to the appropriate home instead of loading a preview or live Community. This does not change native release channels.
- Desktop web inputs use the browser's regular editing controls and the physical keyboard. On mobile browsers, the Nuri touch keyboard opens when the user focuses an input.
- Guest chat uses Nuri's normal header, avatars, messages, layout and composer. The opening message asks for an optional approximate age in chat; before the first send, the normal confirmation dialog explains how AI processes it.
- The last 60 messages and optional age are stored locally and can be resumed in the same browser for 30 days since last use. The expired record is removed the next time a guest screen reads it. Age and a small window of conversation are submitted on each turn, not the full transcript.
- After login, an explicit import saves the reviewed transcript to the current Nuri account. It does not send data to Google, import a separate age field, modify the child's profile or seed AI memory. The account can retrieve or delete its own copy. Account deletion also deletes imported transcripts.
- On the server a signed first-party cookie identifies the guest for quota purposes. A separate rotated network hash only limits abuse; it cannot recover or identify a conversation. The quota database stores keyed hashes and counters, not raw IPs or family data.
- Budget reservations count a conservative maximum for the outgoing input plus a 220-token output allowance. Daily UTC limits: 4,500 per guest, 13,500 per network, 150,000 site-wide. Reservations are atomic and not refunded on provider failure. Clearing the chat does not clear the quota cookie. No automatic upstream retries or tool calls.

## Enable after preview verification

1. Apply both guest migrations to the intended Supabase environment, using the normal migration-review process. The quota and archive tables and functions are service-role only.
2. With the existing server-only Supabase service-role and OpenAI credentials, add a separate server-only `NURI_GUEST_RATE_SECRET` (32 or more high-entropy characters). Never use `EXPO_PUBLIC_` for this secret. This route expects the Vercel HTTPS edge in production.
3. Set `NURI_WEB_GUEST_CHAT_ENABLED=1` on the backend and `EXPO_PUBLIC_WEB_GUEST_CHAT_ENABLED=1` for the Expo web build. Both default off. For rollback, turn off the backend flag first to make the API fail closed, then rebuild web with the guest entry disabled.
4. In preview, verify browser chat, reload, clear, rate-limit refusal, and unchanged registration/Google sign-in. Verify the published privacy notice explicitly covers guest chat processing and local retention before enabling production.

Do not reuse a signed-in user's child profile, history or permissions for a guest. Do not add search, audio, uploads or tools to this route without a separate budget and privacy review.
