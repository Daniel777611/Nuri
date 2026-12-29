# International Alpha: Anna Su

Off by default. Only use the Nuri-Testing Alpha backend. Set a dedicated
server-only ELEVENLABS_API_KEY for the approved workspace via secret storage;
never package it in a client or copy it from another project. Select the library
voice Anna Su – Trustworthy, Clear and Natural (r6qgCCGI7RWKXCagm158).
Confirm the subscription and API entitlement using a short synthetic line.
Enable NURI_ALPHA_VOICE=anna_su only after both the entitlement and native
client are verified. Unset the switch to roll back. Never substitute a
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
