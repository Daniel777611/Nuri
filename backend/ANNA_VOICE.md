# International Alpha: Anna Su

Off by default. Only use the Nuri-Testing Alpha backend. Set a dedicated
server-only ELEVENLABS_API_KEY for the approved workspace via secret storage;
never package it in a client or copy it from another project. Select the library
voice Anna Su – Trustworthy, Clear and Natural (r6qgCCGI7RWKXCagm158).
Confirm the subscription and API entitlement using a short synthetic line.
In the international Alpha preview, set NURI_VOICE_CHECK_SHA to a single
reviewed 40-character commit when validating a new key. For builders with no
injected Git metadata, first verify the dashboard environment, branch, repository
and Git SHA, then prefix the SHA with `ordashtech/nuri:preview:Testing-Backend-Alpha:`
in the Preview branch override only. This mode also requires the actual Git
checkout, isolated database, Alpha flag and selected voice. Only a build of
that exact commit runs the short fixed Chinese check (one billable call per
matching build; clear the selector before a redeploy). Check the preflight
result before allowing client rollout. NURI_ALPHA_VOICE=anna_su advertises
the opt-in capability; do not roll out new clients before native verification.
Unset the switch to roll back. Never substitute a
different voice on a failed Anna request.

* Authenticated GET /api/voice/config returns voice, provider and consent_version.
  An enabled provider is configuration, not a guarantee of credits.
* Require current AI consent and separate user consent for sending the
  spoken text to ElevenLabs. Supply voice=anna_su and the header
  X-Nuri-Voice-Consent: elevenlabs-v1. On withdrawal stop playback and cancel
  pending work. Keep existing chat ownership, article edition, part and podcast
  checks. Verify X-Nuri-Voice before playback. Invalidate cached audio on
  account, provider, voice or edition changes. Old clients without the new
  consent header continue to use their existing voices.
* Live: include manual_turns=true, verify the returned voice and call
  nuriRealtime.answer(sdp,true,locale,true,"anna_su"). Only the native app
  processes speak_text {requestId,text} from the trusted main frame. Use
  authenticated POST /api/push/narration without an edition; play all parts in
  order. Acknowledge playback(requestId,state) with started on first playback,
  ended after the last part, or error. Cancel on stop_speech {requestId},
  disconnect, user change or consent withdrawal. Never pass tokens into WebKit.
* Before rollout, verify new/old clients, interrupted speech, withdrawal, mixed
  Mandarin/English, long texts, correct voice, cost and first-audio latency.
  Offline tests mock the vendor; character alignment is not acoustic validation.

## International Alpha playback contract

The web profile offers an authenticated preview on the existing Alpha branch
origin only. ElevenLabs consent stays in memory for that tab and account.
Chat uses the original message audio route. Reading and podcast requests
send the entire owned edition with the same locale, mode and version on
every part. A provider, voice, consent, edition or audio mismatch must stop
playback, never switch to the device voice. Managed calls require both
`voice=anna_su` and `manual_turns=true` with the voice consent header.

On `POST /api/push/narration`, the 24,000 character limit still applies.
Use zero-based `part` up to the actual `X-Nuri-Narration-Part-Count` minus
one and `X-Nuri-Narration-Has-More: true|false` (not 1|0). There is no
121-part cap on this route. Never shorten a versioned text to fit a part.
The separate reply-audio route still uses the original JSON protocol.

Test the exported Alpha app with `node --test scripts/test-anna-web.mjs`
from native-ios (optionally set NURI_ANNA_DIST). It uses isolated fixtures
and intercepts network traffic; it does not test credits or perceived sound.
