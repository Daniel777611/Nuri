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
import re
import time
from dataclasses import replace
from typing import Optional

import anyio

from backend.nuri_core import brain_v2, family_store, summary_facts, temporal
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
                      "help_preference", "info_source", "concern_other", "content_frequency")
        ),
        ",".join(sorted(str(c) for c in (profile.get("top_concerns") or []))),
    ]
    for child in sorted(children, key=lambda c: str(c.get("birth_date") or "")):
        rows.append("|".join((
            str(child.get("id") or ""),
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
    target_child_id: Optional[str] = None, query: str | None = None,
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
    # Keep only the last query's ranking per account/scope, never the query text.
    fingerprint = state.fingerprint
    if query is not None:
        fingerprint += ":" + hashlib.sha256(query.encode()).hexdigest()
    cached = _cache.get(cache_key)
    if cached and cached[0] == fingerprint and cached[2] > time.monotonic():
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
    ranking = {} if query is None else {"query": query, "include_unassigned": not state.child_profiles}
    standing_block, memory_block, follow_up_block = await asyncio.gather(
        ports.standing_context(uid, **scope),
        ports.memory_context(uid, **scope, **ranking),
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
    _cache[cache_key] = (fingerprint, enriched, time.monotonic() + ttl_s)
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
    if not _evidence_supports_fact(item, quote, child, children):
        return None
    original = set(family_store._child_mention_spans(parent_text, children))
    offset = parent_text.index(quote)
    while offset != -1:
        if any((offset + start, offset + end, i) not in original for start, end, i in spans):
            return None
        offset = parent_text.find(quote, offset + 1)
    target = brain_v2.ground_turn([], parent_text, children)
    if target.unbound_facts or (target.corrected and target.child != child):
        return None
    name = str(child.get("nickname") or "")
    if sum(char.isalnum() for char in quote) < sum(char.isalnum() for char in name) + 2:
        return None
    return str(child["id"])


_HOUSEHOLD_SUBJECT = re.compile(
    r"家长|家長|父母|爸妈|爸媽|妈妈|媽媽|爸爸|全家|家庭|我们|我們|"
    r"\b(?:parent|parents|family|household|we|our|mother|father)\b", re.I,
)
_CHILD_SUBJECT = re.compile(
    r"孩子|宝宝|寶寶|小孩|儿子|兒子|女儿|女兒|"
    r"\b(?:child|baby|toddler|son|daughter)\b", re.I,
)
_GENERIC_PIECES = {"最近", "这周", "這週", "孩子", "宝宝", "寶寶", "现在", "現在", "开始", "開始", "已经", "已經", "喜欢", "喜歡", "偏好", "需要"}


def _fact_pieces(text: str) -> set[str]:
    chunks = re.findall(r"[\u3400-\u9fff]+", text)
    chinese = {chunk[i:i + 2] for chunk in chunks for i in range(len(chunk) - 1)}
    words = set(re.findall(r"[a-z]{4,}", text.lower())) - {
        "likes", "loves", "enjoys", "child", "children", "baby", "toddler",
        "started", "recently", "always", "still", "with", "have", "been",
    }
    return (chinese - _GENERIC_PIECES) | words


_DENIED = re.compile(
    r"[没沒]有|不再|并非|並非|不存在|已[经經]?解[决決]|[无無](?:睡眠|夜醒|过敏|過敏)|"
    r"\b(?:no|never|not|without|resolved|[a-z]+n['’]t)\b", re.I,
)
_RARE = re.compile(r"很少|极少|極少|偶[尔爾]|\b(?:rarely|seldom|occasionally)\b", re.I)
_OFTEN = re.compile(r"[经經]常|频繁|頻繁|每天|每晚|\b(?:often|frequently|always|daily|nightly)\b", re.I)


def _conflicting_claim(original: str, value: str) -> bool:
    """Do not invert explicit denials or opposing frequencies on a shared topic."""
    pieces = _fact_pieces(value)
    tags = set(family_store.memory_taxonomy.tags_in(value))
    # "not A but B" negates only A. Keep the usual topic/frequency tests
    # for each clause instead of suppressing the affirmed replacement too.
    for clause in re.split(r"[,，;；。.!?！？\n]+|\bbut\b", original, flags=re.I):
        if not (pieces & _fact_pieces(clause) or tags.intersection(family_store.memory_taxonomy.tags_in(clause))):
            continue
        if (bool(_DENIED.search(clause)) != bool(_DENIED.search(value))
                or (_RARE.search(clause) and _OFTEN.search(value))
                or (_OFTEN.search(clause) and _RARE.search(value))):
            return True
    return False


def _evidence_supports_fact(item: dict, quote: str, child: dict, children: list[dict]) -> bool:
    """A real quote must also support this fact, not another child's fact."""
    value = str(item.get("value") or item.get("note") or "")
    if any(other != child for other in family_store.child_mentions(value, children)):
        return False
    # Strip the exact matched nickname, not each nested sibling's name.
    name = str(child.get("nickname") or "").strip().casefold()
    normalized = quote.casefold().replace(name, " ")
    value_text = value.casefold().replace(name, " ")
    if _conflicting_claim(normalized, value_text):
        return False

    category = str(item.get("category") or "fact")
    described_tags = set(family_store.memory_taxonomy.tags_in(
        f"{item.get('key') or item.get('topic') or ''} {value_text}"))
    quoted_tags = set(family_store.memory_taxonomy.tags_in(normalized))
    if described_tags and quoted_tags:
        return bool(described_tags & quoted_tags)
    if _fact_pieces(normalized) & _fact_pieces(value_text):
        return True
    described = family_store.memory_taxonomy.classify(item)
    quoted = family_store.memory_taxonomy.classify({"category": category, "value": normalized})
    if described.subcategory != family_store.memory_taxonomy.UNSORTED:
        return described.subcategory == quoted.subcategory
    # Bare quote lookups and legacy label-only rows have no prose to compare.
    return not value or (value == item.get("key") and value.isascii() and value.isidentifier())


def _parent_proof(item: dict, parent_text: str) -> bool:
    """A quote is transient evidence, not another copy of the transcript."""
    proof = str(item.get("parent_evidence") or "").strip()
    value = str(item.get("value") or item.get("note") or "").strip()
    if len(proof) < 2 or proof not in parent_text or not value or len(value) > 240:
        return False
    if _conflicting_claim(proof, value):
        return False
    shared = _fact_pieces(value) & _fact_pieces(proof)
    return value in proof or bool(shared - {"我们", "家长", "希望", "经常", "总是", "今天", "可以", "他们"})


_OTHER_OR_PRIVATE = re.compile(
    r"别人|別人|朋友|邻居|鄰居|同事|亲戚|親戚|帖子|群里|群裡|转述|假如|假设|如果|"
    r"不要记|别记|不要記|忘掉|不保存|叫做|名字|出生|生日|月龄|月齡|\d+\s*(?:个?月|岁|歲)|"
    r"@|https?://|\d{5}|\b(?:friend|someone|neighbor|post|hypothetical|birthday|months? old|years? old|forget)\b", re.I,
)


def _pending_report(item: dict, parent_text: str) -> bool:
    # Never weaken evidence rules for allergies, constraints, or a named child.
    return (item.get("category") == "child_state" and not item.get("child_evidence")
            and not _OTHER_OR_PRIVATE.search(parent_text)
            and not _OTHER_OR_PRIVATE.search(str(item.get("value") or ""))
            and not _conflicting_claim(parent_text, item["value"]))


def _unquoted_memory_scope(item: dict, parent_text: str, children: list[dict]) -> tuple[bool, Optional[str]]:
    """Keep child-only facts out of the household scope when evidence is absent."""
    category = str(item.get("category") or "fact")
    value = str(item.get("value") or "")
    subject = f"{item.get('key') or ''} {value}"
    if _conflicting_claim(parent_text, value):
        return False, None
    named = family_store.child_mentions(subject, children)
    child_only = (category == "child_state" or item.get("scope") == "child"
                  or bool(named) or bool(_CHILD_SUBJECT.search(subject)))
    if child_only:
        if len(children) == 1 and children[0].get("id"):
            return True, str(children[0]["id"])
        return False, None
    if len(children) > 1 and (family_store.child_mentions(parent_text, children)
                              or _CHILD_SUBJECT.search(parent_text)):
        # "The family likes ..." in model output is not evidence. The parent
        # must have independently said it about the household, even when just
        # one sibling was named elsewhere in this turn.
        household_clauses = (
            part for part in re.split(r"[,，;；。.!?！？\n]+", parent_text)
            if _HOUSEHOLD_SUBJECT.search(part) and not family_store.child_mentions(part, children)
            and not _CHILD_SUBJECT.search(part)
        )
        pieces = _fact_pieces(_HOUSEHOLD_SUBJECT.sub(" ", subject))
        if not any(pieces & _fact_pieces(_HOUSEHOLD_SUBJECT.sub(" ", part)) for part in household_clauses):
            return False, None
    return True, None


def _scoped_retirements(
    requested: list[dict], known: list[dict], parent_text: str, children: list[dict],
) -> list[dict]:
    targets = family_store.child_mentions(parent_text, children)
    grounded = brain_v2.ground_turn([], parent_text, children)
    if grounded.unbound_facts or (targets and grounded.ambiguous):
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
        roster = await family_store.load_children(user_id) if guarded else []
        original_children = _child_snapshot(roster) if guarded else ""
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

    alpha = guarded and family_store.runtime.alpha_features_available()
    if alpha and (explicit := family_store.explicit_link_preference(parent_text)):
        if await still_current():
            try:
                await family_store.upsert_memories(
                    [explicit], user_id=user_id, child_id=None, source_type=source_type, source_id=source_id,
                )
            finally:
                _evict(user_id)
        return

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
    # A verified edit does not require a second interpretation by a model.
    # A missing slot leaves the existing length threshold and path intact.
    edit = summary_facts.direct_child_edit(parent_text, roster)
    if edit:
        child_id, old, new, keys = edit
        try:
            row = await family_store.direct_edit_target(user_id, child_id, source_id, old, keys)
            if row:
                if await still_current():
                    try:
                        await family_store.apply_direct_edit(user_id, child_id, source_id, row, new)
                    finally:
                        _evict(user_id)
                return
        except Exception as e:
            print(f"[warn] family: direct_edit: {type(e).__name__}")
            return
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
        grounded = brain_v2.ground_turn(history, parent_text, children)
        # Neither a model's guessed scope nor a one-child roster is evidence
        # for writing, retiring or scheduling against a different subject.
        if alpha:
            print(f"[memory] candidates={len(memories)} followups={len(extracted.get('follow_ups', [])) if isinstance(extracted, dict) else 0}")
        if grounded.unbound_facts or (grounded.ambiguous and len(children) == 1):
            if alpha:
                print("[memory] skipped=ambiguous_subject")
            return
        # Check the parent's complete statements, not a model-selected excerpt.
        # The extractor also sees previous turns and may repeat an older claim.
        recent = history[-family_store.EXTRACTION_MESSAGES:]
        by_child = summary_facts.recent_child_claims(recent, children) if len(children) > 1 else {}
        general = summary_facts.recent_claims(recent, children) if len(children) <= 1 else {}

        def contradicts(child_id: Optional[str], *parts: Optional[str]) -> bool:
            claims = by_child.get(child_id, general)
            return any(part and not summary_facts.compatible_summary(part, claims) for part in parts)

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
            reports = []
            for item in memories:
                if alpha and not _parent_proof(item, parent_text):
                    print("[memory] skipped=unsupported")
                    continue
                if (alpha and not children and not grounded.ambiguous and not grounded.corrected
                        and _pending_report(item, parent_text) and not contradicts(None, item.get("value"))):
                    reports.append(item)
                    continue
                child_id = _memory_child_id(item, parent_text, children)
                # Never turn a rejected quote into an unscoped household fact.
                if not child_id and item.get("child_evidence"):
                    continue
                if not item.get("child_evidence"):
                    allowed, inferred_child = _unquoted_memory_scope(item, parent_text, children)
                    if not allowed:
                        if alpha:
                            print("[memory] skipped=scope")
                        continue
                    child_id = inferred_child
                if contradicts(child_id, item.get("value")):
                    continue
                if _memory_changed(known, current_known, child_id=child_id,
                                   category=item.get("category") or "fact",
                                   key=item.get("key") or "", replaces=item.get("replaces") or ""):
                    conflicting_scopes.add(child_id)
                    continue
                grouped.setdefault(child_id, []).append(
                    {k: v for k, v in item.items() if k != "child_evidence"}
                )
            if reports and await still_current():
                await family_store.upsert_memories(
                    reports, user_id=user_id, child_id=None, source_type="chat",
                    source_id=source_message_id, pending=True,
                )
            for child_id, rows in grouped.items():
                if not await still_current():
                    return
                replacement = None
                if guarded and child_id and grounded.child and grounded.child.get("id") == child_id:
                    replacement = summary_facts.named_replacement(parent_text, children, child_id)
                await family_store.upsert_memories(
                    rows, user_id=user_id, child_id=child_id,
                    source_type=source_type, source_id=source_id,
                    replacement=replacement,
                )
        if isinstance(extracted, dict):
            follow_ups = []
            for item in extracted.get("follow_ups", []):
                if alpha and not _parent_proof(item, parent_text):
                    print("[memory] skipped=followup_unsupported")
                    continue
                if family_store.resolved_topic(parent_text, str(item.get("topic") or "")):
                    continue
                child_id = _memory_child_id(item, parent_text, children)
                if item.get("child_evidence") and not child_id:
                    continue
                if not child_id and item.get("scope") == "child" and grounded.child and not grounded.ambiguous:
                    child_id = grounded.child.get("id")
                if not child_id and item.get("scope") == "family":
                    allowed, inferred_child = _unquoted_memory_scope(
                        {"category": "fact", "key": item.get("topic"), "value": item.get("note")},
                        parent_text, children,
                    )
                    if not allowed or inferred_child:
                        continue
                if not child_id and (item.get("scope") in {"child", "unknown"}
                                     or (len(children) > 1 and item.get("scope") != "family")):
                    continue
                if child_id in conflicting_scopes or contradicts(child_id, item.get("topic"), item.get("note")):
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
        print(f"[warn] family: extract_and_upsert_memories: {type(e).__name__}")
    finally:
        if writing:
            _evict(user_id)
