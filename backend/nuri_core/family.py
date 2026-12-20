"""1 家庭模型 — 身份 阶段 偏好 约束.

Owns everything durable about a family: the onboarding answers, the children,
the long-term memories, and the open follow-ups. Every other subsystem reads
家庭状态 from here rather than going to the tables itself, which is what stops
the same profile row from being fetched three times a turn.

Two properties this layer exists to provide:

**A cheap half and an expensive half.** The profile row is already in hand when
a turn starts — main.py loads it to log the normalized input — so `core()` is
free and synchronous. The knowledge model only needs the free half to write a
search query, so retrieval starts immediately while memories are still loading.
In the linear pipeline the search waited behind them.

**A fingerprint.** A family's durable facts change on the order of days; the
old pipeline re-fetched and re-rendered them on every single turn. `core()`
produces a fingerprint over the facts that matter, so the enriched half can be
served from cache when nothing has moved, and is provably fresh when it has.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import time
from dataclasses import replace
from typing import Optional

import anyio

from backend.nuri_core import brain_v2, family_store, temporal
from backend.nuri_core.contracts import FamilyState
from backend.nuri_core.inflight import ReadFence
from backend.nuri_core.ports import CorePorts

#: How long an enriched state may be served from cache. Short on purpose:
#: memory extraction runs as a background task right after a turn, so the
#: window is sized to "the parent is still typing the next message", not to
#: "nothing has changed today". `invalidate` handles the known writes; this
#: bounds the unknown ones.
DEFAULT_TTL_S = 60.0

#: (fingerprint, state, expires_at) keyed by (uid, child scope). Per-process, which on
#: serverless means per warm instance — a cache miss costs exactly what the old
#: pipeline paid every time, so a cold start is never worse than the baseline.
_cache: dict[tuple[str, str], tuple[str, FamilyState, float]] = {}
_reads = ReadFence()
_extractions = ReadFence()


def invalidate(uid: Optional[str]) -> None:
    """Drop a family's cached state. Called after anything writes to
    user_memories, follow_ups, children or the profile row."""
    if uid:
        _extractions.invalidate(uid)
        _evict(uid)


def _evict(uid: str) -> None:
    # Finishing an older extraction must not cancel a newer parent correction.
    _reads.invalidate(uid)
    for key in list(_cache):
        if key[0] == uid:
            _cache.pop(key, None)


def clear_cache() -> None:
    _extractions.clear()
    _reads.clear()
    _cache.clear()


def _fingerprint(profile: dict, children: list) -> str:
    """Hash the facts that would change the rendered blocks.

    Deliberately does not include memories: they are what the fingerprint is
    used to decide whether to *fetch*, so reading them to build it would defeat
    the purpose. The TTL covers that drift, and `invalidate` covers the writes
    this process knows about.
    """
    rows = [
        "|".join(
            str(profile.get(k) or "")
            for k in ("nickname", "city", "parent_role", "hobbies",
                      "help_preference", "info_source", "concern_other")
        ),
        ",".join(sorted(str(c) for c in (profile.get("top_concerns") or []))),
    ]
    for child in sorted(children, key=lambda c: str(c.get("birth_date") or "")):
        rows.append("|".join((
            str(child.get("nickname") or ""),
            str(child.get("birth_date") or "")[:10],
            str(child.get("gender") or ""),
            ",".join(sorted(str(a) for a in (child.get("allergies") or []))),
            str(child.get("notes") or ""),
        )))
    return hashlib.sha256("\n".join(rows).encode("utf-8")).hexdigest()[:24]


def _constraints(children: list) -> tuple[str, ...]:
    """Promote hard limits out of free text so the safety layer can see them.

    An allergy buried in a paragraph of profile prose is a fact the reply model
    may or may not weigh. Listed here it becomes a condition other subsystems
    can branch on, and a directive that outranks every learned preference.
    """
    out: list[str] = []
    for child in children:
        name = str(child.get("nickname") or "孩子").strip() or "孩子"
        for allergy in child.get("allergies") or []:
            text = str(allergy).strip()
            if text:
                out.append(f"{name}对{text}过敏")
    return tuple(dict.fromkeys(out))


def core(context_hints: dict, ports: CorePorts, uid: Optional[str] = None) -> FamilyState:
    """The free half: everything derivable from the profile row already loaded.

    No I/O. Whatever this returns is enough for the knowledge model to route
    and search, which is the entire reason it is separated out.
    """
    hints = context_hints or {}
    children = list(hints.get("children") or [])
    profile = {k: v for k, v in hints.items() if k != "children"}

    # The youngest child sets the stage: advice for a household with a newborn
    # and a five-year-old is written for the newborn, and the search query has
    # to be too.
    aged = [(m, c) for m, c in
            ((ports.age_months(str(c.get("birth_date") or "")), c) for c in children)
            if isinstance(m, int)]
    youngest_months, youngest_child = min(aged, key=lambda pair: pair[0]) if aged else (None, None)
    age_labels = [
        label for label in (
            ports.age_label(str(child.get("birth_date") or ""))
            for child in children
        ) if label
    ]

    return FamilyState(
        uid=uid,
        nickname=str(profile.get("nickname") or "").strip(),
        profile_block=ports.profile_ctx(profile, children),
        child_age_context=(
            f"孩子当前年龄：{'、'.join(age_labels)}" if age_labels else ""
        ),
        child_profiles=tuple(children),
        age_months=youngest_months,
        # A family whose only child is still on the way is at the pregnancy
        # stage; age_label reads a due date as weeks of pregnancy.
        stage_label=ports.age_label(str(youngest_child.get("birth_date") or ""))
        if youngest_child else (age_labels[0] if age_labels else ""),
        help_preference=str(profile.get("help_preference") or ""),
        info_source=str(profile.get("info_source") or ""),
        locale=str(profile.get("preferred_locale") or "zh-TW"),
        constraints=_constraints(children),
        fingerprint=_fingerprint(profile, children),
        enriched=False,
    )


async def enrich(
    state: FamilyState, ports: CorePorts, *, ttl_s: float = DEFAULT_TTL_S,
    target_child_id: Optional[str] = None,
) -> FamilyState:
    """The expensive half: long-term memories and due follow-ups.

    Returns the core state unchanged for anonymous sessions — there is nothing
    to remember about a parent who is not signed in, and the two round trips
    would come back empty.
    """
    uid = state.uid
    if not uid:
        return state

    cache_key = (uid, target_child_id or "")
    cached = _cache.get(cache_key)
    if cached and cached[0] == state.fingerprint and cached[2] > time.monotonic():
        hit = cached[1]
        # Re-keyed onto this turn's core rather than returned as-is: the cached
        # entry only supplies the two blocks it was cached for, so a locale
        # switch or any other per-turn field still takes effect.
        return replace(
            state,
            standing_block=hit.standing_block,
            memory_block=hit.memory_block,
            follow_up_block=hit.follow_up_block,
            enriched=True,
            cache_hit=True,
        )

    token = _reads.start(uid)
    scope = {"target_child_id": target_child_id} if target_child_id else {}
    standing_block, memory_block, follow_up_block = await asyncio.gather(
        ports.standing_context(uid, **scope),
        ports.memory_context(uid, **scope),
        ports.follow_up_context(uid, **scope),
    )
    if not _reads.current(uid, token):
        return state
    standing_block = family_store.reconcile_context_with_child_profile(
        standing_block, list(state.child_profiles),
    )
    memory_block = family_store.reconcile_context_with_child_profile(
        memory_block, list(state.child_profiles),
    )
    follow_up_block = family_store.reconcile_context_with_child_profile(
        follow_up_block, list(state.child_profiles),
    )
    enriched = replace(
        state,
        standing_block=standing_block or "",
        memory_block=memory_block or "",
        follow_up_block=follow_up_block or "",
        enriched=True,
        cache_hit=False,
    )
    _cache[cache_key] = (state.fingerprint, enriched, time.monotonic() + ttl_s)
    return enriched


def _memory_child_id(item: dict, parent_text: str, children: list[dict]) -> Optional[str]:
    quote = str(item.get("child_evidence") or "").strip()
    if not quote or quote not in parent_text:
        return None
    # Check offsets against the parent's complete words. A model can quote
    # a real substring yet crop "小米米" to "米米" or "Anna" to "Ann".
    spans = family_store._child_mention_spans(quote, children)
    indexes = {i for _, _, i in spans}
    if len(indexes) != 1:
        return None
    child = children[indexes.pop()]
    if not child.get("id"):
        return None
    original = set(family_store._child_mention_spans(parent_text, children))
    offset = parent_text.index(quote)
    while offset != -1:
        if any((offset + start, offset + end, i) not in original for start, end, i in spans):
            return None
        offset = parent_text.find(quote, offset + 1)
    target = brain_v2.ground_turn([], parent_text, children)
    if target.corrected and target.child != child:
        return None
    name = str(child.get("nickname") or "")
    if sum(char.isalnum() for char in quote) < sum(char.isalnum() for char in name) + 2:
        return None
    return str(child["id"])


def _scoped_retirements(
    requested: list[dict], known: list[dict], parent_text: str, children: list[dict],
) -> list[dict]:
    targets = family_store.child_mentions(parent_text, children)
    grounded = brain_v2.ground_turn([], parent_text, children)
    if targets and grounded.ambiguous:
        return []
    child_id = str((grounded.child or {}).get("id") or "")
    out = []
    for item in requested:
        for row in known:
            if (item.get("category"), item.get("key")) != (row.get("category"), row.get("key")):
                continue
            bound_id = str(row.get("child_id") or "")
            legacy_targets = family_store.child_mentions(str(row.get("value") or ""), children)
            if bound_id:
                if child_id == bound_id:
                    out.append({**item, "child_id": bound_id})
            elif len(children) <= 1 or (
                child_id and len(legacy_targets) == 1 and legacy_targets[0].get("id") == child_id
            ) or (not targets and not legacy_targets and item.get("category") in {"fact", "preference"}):
                out.append(item)
    return out


def _child_snapshot(children: list[dict]) -> str:
    """Compare the identity and profile facts seen before and after extraction."""
    return json.dumps(sorted(children, key=lambda row: str(row.get("id") or "")),
                      sort_keys=True, ensure_ascii=False, default=str)


def _memory_changed(
    before: list[dict], after: list[dict], *, child_id: Optional[str],
    category: str, key: str, replaces: str = "",
) -> bool:
    """Detect a newer write or deletion of this exact child's fact."""
    keys = {value for value in (key, replaces, family_store.memory_taxonomy.bare_key(key)) if value}

    def version(rows: list[dict]) -> list[tuple[str, str, str, str]]:
        return sorted((str(row.get("key") or ""), str(row.get("value") or ""),
                       str(row.get("updated_at") or ""), str(row.get("last_confirmed_at") or ""))
                      for row in rows if str(row.get("child_id") or "") == str(child_id or "")
                      and row.get("category") == category and row.get("key") in keys)

    return version(before) != version(after)


async def extract_and_upsert_memories(
    history: list[dict], user_id: str, source_id: str, source_type: str = "chat",
    *, temporal_context: Optional[temporal.TemporalContext] = None,
) -> None:
    """Learn what this turn revealed about the family, and drop the cache.

    Runs as a fire-and-forget background task so extraction never adds latency
    to the chat reply (or task update) the user is waiting on.

    It lives here rather than in family_store because of the last line: the
    cache belongs to this module, and a write that leaves a stale entry behind
    is how a parent ends up telling NURI the same thing twice. Keeping the
    invalidation in the same function as the write is the only arrangement
    where that cannot be forgotten.
    """
    parent_message = next(
        (m for m in reversed(history)
         if m.get("role") == "user" and str(m.get("text") or "").strip()),
        {},
    )
    parent_text = str(parent_message.get("text") or "")
    source_message_id = str(parent_message.get("id") or "")
    # The chat transport supplies stable message IDs. Legacy synthetic callers
    # without them keep the pre-existing API behavior; the live path rechecks
    # ownership and freshness before any side effect.
    guarded = source_type == "chat" and bool(source_id and source_message_id)
    token = _extractions.start(user_id)
    try:
        if guarded and not await family_store.chat_source_current(source_id, user_id, source_message_id):
            return
        original_children = _child_snapshot(await family_store.load_children(user_id)) if guarded else ""
    except Exception as e:
        print(f"[warn] family: source precheck: {type(e).__name__}")
        return

    async def still_current() -> bool:
        if not _extractions.current(user_id, token):
            return False
        if guarded:
            if not await family_store.chat_source_current(source_id, user_id, source_message_id):
                return False
            if _child_snapshot(await family_store.load_children(user_id)) != original_children:
                return False
        return _extractions.current(user_id, token)

    if family_store.is_explicit_resolution(parent_text):
        try:
            children = await family_store.load_children(user_id)
            if not await still_current():
                return
            if await family_store.close_resolved_follow_ups(
                user_id, parent_text, children, history=history,
            ):
                _evict(user_id)
        except Exception as e:
            print(f"[warn] family: resolve_follow_ups: {e}")
    if not family_store.worth_extracting(history):
        return
    writing = False
    try:
        # What is already remembered goes in with the conversation, so the
        # extractor can update a fact under its old key and retire one the
        # parent has overturned ("不训睡了") instead of storing both.
        read_known = family_store.load_memory_snapshot if guarded else family_store.load_known_memories
        known = await read_known(user_id)
        if not _extractions.current(user_id, token):
            return
        extracted = await anyio.to_thread.run_sync(
            lambda: family_store.extract_memories_sync(history, temporal_context, known)
        )
        if not _extractions.current(user_id, token):
            return
        if not await still_current():
            return
        current_known = await read_known(user_id) if guarded else known
        memories = extracted if isinstance(extracted, list) else extracted.get("memories", [])
        retire = extracted.get("retire", []) if isinstance(extracted, dict) else []
        children = await family_store.load_children(user_id) if (memories or retire or isinstance(extracted, dict)) else []
        conflicting_scopes: set[Optional[str]] = set()
        if memories or retire:
            if not await still_current():
                return
            # Before the upsert: a retired key written again in the same
            # extraction comes back active with its new value.
            writing = True
            retire_rows = []
            for item in _scoped_retirements(retire, known, parent_text, children):
                scope = item.get("child_id") or None
                if _memory_changed(known, current_known, child_id=scope,
                                   category=item.get("category") or "", key=item.get("key") or ""):
                    conflicting_scopes.add(scope)
                    continue
                retire_rows.append(item)
            if retire_rows:
                await family_store.retire_memories(retire_rows, user_id=user_id)
            grouped: dict[Optional[str], list[dict]] = {}
            for item in memories:
                child_id = _memory_child_id(item, parent_text, children)
                # Never turn a rejected quote into an unscoped household fact.
                if not child_id and item.get("child_evidence"):
                    continue
                if _memory_changed(known, current_known, child_id=child_id,
                                   category=item.get("category") or "fact",
                                   key=item.get("key") or "", replaces=item.get("replaces") or ""):
                    conflicting_scopes.add(child_id)
                    continue
                grouped.setdefault(child_id, []).append(
                    {k: v for k, v in item.items() if k != "child_evidence"}
                )
            for child_id, rows in grouped.items():
                if not await still_current():
                    return
                await family_store.upsert_memories(
                    rows, user_id=user_id, child_id=child_id,
                    source_type=source_type, source_id=source_id,
                )
        if isinstance(extracted, dict):
            follow_ups = []
            grounded = brain_v2.ground_turn(history, parent_text, children)
            for item in extracted.get("follow_ups", []):
                if family_store.resolved_topic(parent_text, str(item.get("topic") or "")):
                    continue
                child_id = _memory_child_id(item, parent_text, children)
                if item.get("child_evidence") and not child_id:
                    continue
                if not child_id and item.get("scope") == "child" and grounded.child and not grounded.ambiguous:
                    child_id = grounded.child.get("id")
                if not child_id and (item.get("scope") in {"child", "unknown"}
                                     or (len(children) > 1 and item.get("scope") != "family")):
                    continue
                if child_id in conflicting_scopes:
                    continue
                follow_ups.append({**{k: v for k, v in item.items() if k not in ("child_evidence", "scope")}, "child_id": child_id})
            if not await still_current():
                return
            writing = True
            await family_store.upsert_follow_ups(
                follow_ups, user_id=user_id, source_id=source_id,
                temporal_context=temporal_context, children=children,
            )
    except Exception as e:
        print(f"[warn] family: extract_and_upsert_memories: {e}")
    finally:
        if writing:
            _evict(user_id)
