# NURI Brain V2 · international Alpha integration

Branch: `codex/nuri-brain-v2-alpha` from `Testing-Backend-Alpha@d0c1193`.
This is a development snapshot, not a release. No pricing change. Never point
these features at the user project, Beta/Pro, or the mainland environment.

## What is wired

- **A–D**: raw history stays on the local identity path. Routing history replaces
  saved child identifiers with age derived at the turn's local date. Use a named
  child or an unambiguous reference, not a youngest-child guess. Exclude an
  unrelated sibling's profile and avoid an unscoped summary for multi-child
  turns. A rejected identity is not a new target. The current correction
  takes priority; safety instructions retain priority over ordinary requests.
- **E**: the user chooses an already saved AI reply to draft a table. Draft
  generation does not create a record. Explicit saves append revisions. No
  automatic sharing, reminders, tasks or memory updates.
- **F**: a clear resolution can close a matching follow-up. The existing daily
  email path checks consent before drafting and rechecks consent, destination
  and pending follow-up before sending. This does not enable a scheduler or
  change native APNs delivery. It is not a distributed exactly-once guarantee.
- **G**: optional retrieval via `nuri_content_pool.available_contents` for
  non-medical search turns. Only reviewed metadata is read. Ranking runs in
  the backend. Default off; requires `NURI_REVIEWED_CONTENT_ENABLED=1`,
  the exact testing project and a private, test-only
  `NURI_REVIEWED_CONTENT_DATABASE_URL`. Never pass a DSN to the client.
  Disable via flag; unavailable content must not block the ordinary route.
  Dedicated reading, proactive ranking and geolocation matching remain outside this path.
- **H/I**: reuse existing community consent and response-specific feedback
  routes. No new contact discovery or automatic training. The synthetic
  grounding evaluation measures target selection, not conversation quality.

## Family plan contract

Authenticate with the existing NURI bearer token; Alpha-only. All responses
are private, no-store. IDs and request IDs for plans are UUIDs.
A Plan is `{title, columns: string[], rows: string[][], notes: string[]}`.
Use 2–8 distinct headings, 1–60 rectangular rows with nonempty text, up to
8 notes; maximum 24,000 serialized characters. Saved = `{id, version, plan, updated_at}`.

| Request under /api/family-plans | Payload and response |
| --- | --- |
| POST /drafts | {session_id, message_id, variants?: 1..3, instruction?, base?: Plan} → {plans: Plan[]}; edits require the original reply, base, instruction and one variant. Cell edits only. |
| POST (root) | {plan, request_id, id?, version?} → Saved. Omit id and version on first save; supply both to revise. Retry unchanged payload with the same request_id. |
| GET (root) | {plans: Saved[]} latest version per plan, newest 100. |
| GET /{id} | Saved. Defaults to latest; add version=N to preview an exact saved revision without changing the library. |
| GET /{id}/export?format=docx or xlsx | A4 document; add version=N to export an exact saved snapshot. |
| DELETE /{id} | Remove all revisions owned by this account; 204. |

For a restore, preview the old snapshot. On explicit confirmation, POST its
plan with the plan ID, the **latest version seen by the user** and a fresh
request ID. This appends a revision; it never overwrites history. A 409
requires showing the intervening change before asking for a new decision.
On network retry, reuse the identical payload including the request ID.

Client: ask for explicit save, share or print. 401 sign in; 404 unavailable
or not owned; 409 reload, never overwrite; 422 clarify or adjust;
502/503 keep local draft, no success indication. Existing chat limits apply.
The client must not send raw transcripts or another user's reply.

## Validation and rollback

The combined SQL reference in `brain_v2_family_plans.sql` is for a fresh
disposable database. Do not run it again on Nuri-Testing. Its migrations
are 20261220034854 (plan versions and latest view) and 20261220034931
(previous version index). The backend service role is privileged: every
read, write and export still has to be scoped by the server-authenticated UID.
Client roles cannot query either object directly.

Run from the repository root with test dependencies pytest and pgserver,
the Python requirements and no real service credentials:

    python -m backend.evals.brain_v2_p0
    python -m pytest -q backend/tests --ignore=backend/tests/test_iter3_auth.py --ignore=backend/tests/test_iter4_onboarding.py --ignore=backend/tests/test_parenting_api.py

The three omitted suites require a running API and create accounts or data.
Before rollout: verify the real model with synthetic Alpha families, consent,
SSE timing, privacy wiping, latency and cost. Verify iOS Alpha preview, edits,
sharing and printing on the Mac simulator and device. Roll back via the
previous Alpha code and disable reviewed retrieval; retain version history
and privacy erasure support. Do not drop the table for a code rollback.
