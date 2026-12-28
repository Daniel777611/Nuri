# International Alpha | daily-dynamic v1

Applies to Testing-Backend-Alpha, /api prefix. No user database migration or scheduler change.

* GET /feed/personalized?presentation=category_cards&count=3&tz=America%2FChicago
  respects the IANA day. A library pair is a resource_guide, full_length=false;
  do not label it a long read based on an old U2 wire lane. The current article
  supplies the title. Same-day receipts never restore a revoked pair. Where
  tracking is permitted, encrypted owner-scoped pointers are retained for up to
  14 previous local dates at the next write, under recommendation snapshot deletion.
* GET /feed/daily-post?tz=... remains the daily writer and notification source.
  Chinese U1: 3–5 tips or 3–4 complete illustrated steps, 150–350 Han characters.
  Chinese U2: 3–5 titled chapters plus intro and summary, 800–1600 body characters.
  Only with research consent and budget may a failed draft use one more source
  pass. Five required images do not fit existing clients. Rewrite from fresh
  evidence, never truncate. Optional first-paragraph chapter art is bound by ID;
  it is not a cover. Old IDs still open via the original detail and asset routes.
* GET /feed/recent-readable?category=all|articles|podcasts|videos|activities&tz=...&locale=zh-CN
  uses the same bearer auth. Try today's existing endpoints first. If needed,
  request this no-store fallback. Response: {state: ready|empty|partial, day,
  category, items: [{kind, id, day, is_history:true, content_version, card,
  playback_mode:podcast|null}]}. Keep item.day, not envelope.day. No notifications
  required. Revalidates up to 32 prior ready rows per daily lane. All unions
  available lanes and deduplicates; podcasts reuse the script, version and ID of
  a daily post, not a second synthetic U3 ID. Playback uses narration_mode=podcast.
  Do not autoplay, rewrite a date, or substitute different content for a withdrawn ID.
* GET /feed/hot-topics?locale=zh-CN&category=all&limit=10: public library articles
  also eligible for general editorial display, sorted by reviewed_at descending.
  This is not a readership chart. Omit when empty; never substitute personal rows.
