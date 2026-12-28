# International Alpha · P01 contextual-art-v1

## Cold start / public display

GET /api/feed/hot-topics?category=all&locale=zh-CN&limit=10 (no identity, no-store).
Categories: all, articles, podcasts, videos, activities. Locales: zh-CN, zh-TW, en.
This is an additional section, not personal history or evidence of delivery.

- contract=p01-v1, category, locale, state=ready|empty. Read cards (upper shelf) and
  items (lower topics) independently. Each has at most limit (1–20). Hide empty sections.
  Cards interleave formats, most recently reviewed first per category. Topics retain
  ranking_basis=editorial_reviewed_at_desc, popularity_available=false, reading_kind=resource_guide.
  Match by source_url across sections and with today's personal cards; do not double render.
- Fixed releases: id, content_version, category, push_template, locale, title, summary,
  publisher, source_url (external target, not a private reader ID), reviewed_at, valid_until,
  cover, thumbnail, image_url, thumbnail_url. Videos include video_id; public activities
  are general online events with starts_at and ends_at. Do not replace local events.
  Legacy items may have only source_url/title and original metadata. No synthetic IDs for saves.
- A public asset has url, asset_id, cache_key, slot, source_slot, origin, generated,
  license, display_allowed, alt, credit, source_url and expires_at. Show a localized AI
  illustration label whenever generated=true. A thumbnail may reuse the cover bytes.
  Don't display expired media, persist a private asset, or infer availability from a URL.
  A video probe is not a guarantee of playback. Public GET never generates media.
- Server-only RELEASES and ARTWORK in feed/public_selection.py are deliberately empty.
  No DB binding or implicit permission from a trusted domain, personalized delivery or search.
  Only independently authorized, verified, manually released metadata is eligible: explicit
  public and display grants, provenance and approval references, availability, matching
  locale, general audience, low risk and dates. Use placement card or topic.
  A visual is required unless explicitly text-only. Match source URL, version, slot
  (cover/topic/thumbnail) and digest(locale, template, title, summary). Only approved
  originals or previously released generated illustrations, never temporary signed URLs.
  U4 requires a canonical watch URL and a fresh positive probe. No quota padding.
  Legacy library topics require explicit public and display permissions plus the
  existing live editorial gate. Never add fixture rows to the release lists.

## Daily reader

Authenticated GET /api/feed/daily-post and /api/feed/daily-post/{row_id} retain
blocks, asset_ids, citations, content_version and assets. New context-v2 editions add
cover and thumbnail objects, each nullable. Require the same authorized owner and
content_version when handling private URLs; use only the existing bearer-authenticated
/api/feed/daily-post/{row_id}/assets/{asset_id} on the Alpha origin. Private images
never use bare image_url or thumbnail_url. Respect no-store. A different version,
account, revoked grant or 404 is not an invitation to substitute unrelated artwork.

- The first intro is the only cover slot. An approved original uses role cover;
  generated art uses intro_illustration, step_illustration or chapter_illustration.
  Step-only and chapter-only editions do not promote a body image. Pre-v2 covers and
  version hashes are preserved. Use the thumbnail variant of a cover for podcast reuse.
- An exact license match for a cited work, source version, slot and art_context takes
  priority. Otherwise use the existing illustrator on requested slots only. Required
  steps take priority over optional requests within four total; a missing required image
  rejects the draft. An abstract article may be text-only. No extra generation on reads.
  In-flight coalescing is per owner, loop, model and editorial context, not distributed.
- /health: push_illustrator_configured is configuration only; push_illustrator_model
  returns an allowlisted name or custom/off. Check feed.illustrate execution events for
  actual calls. No health probe proves the generated scene or iOS display is correct.
