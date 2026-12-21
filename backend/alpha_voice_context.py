"""Bounded, read-only context for a consented Alpha live voice call."""

import asyncio
import json
import re

import anyio
from fastapi import HTTPException

from backend import family_plans, stores
from backend.nuri_core import brain_v2, context_budget, family_store, state_store, summary_facts, turn_receipt

_MESSAGE_LIMIT = 16
_MESSAGE_CHARS = 220
_RELEVANT_MEMORY_CHARS = 900
_GENERAL_MEMORY_CHARS = 900
_STANDING_CHARS = 720
_SUMMARY_CHARS = 1600
_PROFILE_CHARS = 960
_LINK_OR_EMAIL = re.compile(
    r"https?://[^\s]+|www\.[^\s]+|[\w.+-]+@[\w.-]+\.[a-z]{2,}", re.IGNORECASE,
)


def _private_text(value: object, children: list[dict], limit: int) -> str:
    if not isinstance(value, str):
        return ""
    # Bound processing before applying the shared profile redactor. Never send
    # pasted links, account emails, or the child's stored name/birth date.
    without_links = _LINK_OR_EMAIL.sub("[redacted]", value[:8192])
    plain = family_store.redact_child_profile_text(without_links, children)
    return " ".join(plain.split())[:limit].strip()


_RECEIPT = turn_receipt.RECEIPT_PATH


async def _recent_text(sb, session_id: str) -> list[dict]:
    result = await anyio.to_thread.run_sync(
        lambda: sb.table("chat_messages").select(
            "id,role,text,created_at,transition_kind:transition->>kind,"
            f"roster_context:{_RECEIPT}->>roster_context,plan_context:{_RECEIPT}->>plan_context"
        )
        .eq("session_id", session_id).in_("role", ["user", "ai"])
        .order("created_at", desc=True).order("id", desc=True).limit(_MESSAGE_LIMIT + 1).execute(),
        abandon_on_cancel=True,
    )
    rows = []
    for raw in reversed(result.data or []):
        # Reconstruct only the two scope fields, not the full private owner receipt.
        metadata = {key: raw[key] for key in ("roster_context", "plan_context") if raw.get(key) is not None}
        rows.append({**raw, "transition": {turn_receipt.OWNER_KEY: {"metadata": metadata}}})
    return rows


async def _recall(
    uid: str, query: str, children: list[dict], *,
    child_claims: dict[str, dict[str, bool]] | None = None,
) -> tuple[str, str]:
    rows = family_store.voice_memory_rows(await family_store.load_known_memories(uid), children)
    if child_claims:
        # Check before ranking and before stripping IDs. Two siblings may
        # have identical notes; the household's own rows are independent.
        rows = [row for row in rows if summary_facts.compatible_summary(
            row["value"], child_claims.get(row.get("child_id"), {}),
        )]
    facts = [
        {"text": str(row.get("value") or ""), "category": row.get("category", "fact")}
        for row in rows
        if row.get("category") != family_store.STANDING_CATEGORY and row.get("value")
    ]
    ranked = context_budget.select_memories(facts, query[:600], top_k=8)

    def render(items: list[dict]) -> str:
        return "\n".join(
            f"{family_store.MEMORY_CATEGORY_LABELS.get(item['category'], '其他信息')}：{item['text']}"
            for item in items
        )

    return render([item for item in ranked if item["score"] > 0]), render(facts[:12])


def _profile_text(profile: dict, children: list[dict]) -> str:
    # Preserve the narrower disclosure used by older clients.
    safe_profile = {key: value for key, value in profile.items() if key in (
        "parent_role", "top_concerns", "concern_other", "help_preference", "info_source",
    )}
    child_facts = []
    for index, child in enumerate(children, 1):
        age = family_store.stage_label(str(child.get("birth_date") or ""))
        facts = family_store.profile_ctx({}, [{
            "gender": child.get("gender"), "allergies": child.get("allergies"),
            "notes": child.get("notes"),
        }])
        if age or facts:
            child_facts.append(f"孩子 {index}：{'；'.join(filter(None, (age, facts)))}")
    return _private_text("；".join(filter(None, (family_store.profile_ctx(safe_profile), *child_facts))),
                         children, _PROFILE_CHARS)


def _confirmed_profile(profile: dict, children: list[dict]) -> dict:
    """Render the owner's explicitly shared onboarding fields as facts."""
    caregiver = {}
    for key in ("nickname", "city", "concern_other", "hobbies"):
        if value := _private_text(profile.get(key), [], 100):
            caregiver[key] = value
    for key, labels in (
        ("parent_role", family_store.PARENT_ROLE_LABELS),
        ("help_preference", family_store.HELP_PREF_LABELS),
        ("info_source", family_store.INFO_SOURCE_LABELS),
    ):
        if label := labels.get(profile.get(key)):
            caregiver[key] = label
    concerns = profile.get("top_concerns")
    if isinstance(concerns, list):
        values = [
            family_store.CONCERN_LABELS[code] for code in concerns
            if isinstance(code, str) and code in family_store.CONCERN_LABELS
        ]
        if values:
            caregiver["top_concerns"] = list(dict.fromkeys(values))

    profiles = []
    for child in children[:12]:
        facts = {}
        if nickname := _private_text(child.get("nickname"), [], 80):
            facts["nickname"] = nickname
        saved_date = str(child.get("birth_date") or "")[:10]
        if age := family_store.age_label(saved_date):
            facts.update(birth_date=saved_date, current_age=age)
        elif stage := family_store.pregnancy_label(saved_date):
            facts.update(due_date=saved_date, pregnancy_stage=stage)
        if gender := family_store.GENDER_LABELS.get(child.get("gender")):
            facts["gender"] = gender
        allergies = child.get("allergies")
        if isinstance(allergies, list):
            values = [_private_text(value, children, 80) for value in allergies[:6]]
            if values := list(filter(None, values)):
                facts["allergies"] = values
        if notes := _private_text(child.get("notes"), children, 180):
            facts["notes"] = notes
        # Preserve empty slots between siblings so "child 2" still refers
        # to the second record in the confirmed profile.
        profiles.append(facts)

    while profiles and not profiles[-1]:
        profiles.pop()
    return {key: value for key, value in (("caregiver", caregiver), ("children", profiles)) if value}


def _memory_text(block: str, children: list[dict], seen: set[str], limit: int) -> str:
    # The existing retrieval helper groups facts by category. Deduplicate the
    # individual facts so the fallback can add other cross-conversation context.
    recalled = family_store.reconcile_context_with_child_profile(block, children)
    out = []
    remaining = limit
    for line in recalled.splitlines():
        _, separator, value = line.partition("：")
        for fact in (value if separator else line).split("；"):
            text = _private_text(fact, children, 180)
            key = text.casefold()
            if text and key not in seen and len(text) < remaining:
                out.append(text)
                seen.add(key)
                remaining -= len(text) + 1
    return "\n".join(out)


async def _compatible_summary(sb, uid, session_id, children, truncated):
    if not session_id or len(children) > 1:
        return ""
    summary, _ = await state_store.load(session_id)
    if summary and truncated and not await turn_receipt.summary_scope_matches(sb, uid, session_id, children):
        return ""
    return summary


async def _history_context(sb, uid: str, session_id: str | None, children: list[dict]) -> dict:
    rows = await _recent_text(sb, session_id) if session_id else []
    truncated = len(rows) > _MESSAGE_LIMIT
    boundary = turn_receipt.roster_boundary(uid, children, rows, session_id)
    rows = rows[boundary:][-_MESSAGE_LIMIT:]
    rows = [row for row in rows if row.get("transition_kind") not in {"_nuri_generation_claim", "memory_context"}]
    parent = [i for i, row in enumerate(rows) if row.get("role") == "user"]
    query = (rows[parent[-1]].get("text") or "") if parent else ""
    subject = brain_v2.ground_turn(rows, query, children) if parent else None
    correction = None
    if subject and subject.corrected:
        correction = parent[-1]
    elif len(parent) > 1 and brain_v2.follows_correction(rows, query, children):
        correction = parent[-2]
    if correction is not None:
        # Match typed chat while extraction is pending: preserve the correction
        # itself and current constraints, not the prose it just contradicted.
        rows = rows[correction:]
    skip_recall = correction is not None or (subject is not None and subject.ambiguous)
    if skip_recall:
        recalled = asyncio.sleep(0, result=("", ""))
    elif len(children) > 1:
        recalled = _recall(uid, query, children, child_claims=summary_facts.recent_child_claims(rows, children))
    else:
        recalled = _recall(uid, query, children)
    standing, (related, general), summary = await asyncio.gather(
        family_store.voice_standing_context(uid, children),
        recalled,
        _compatible_summary(sb, uid, session_id, children, truncated)
        if not boundary and not skip_recall else asyncio.sleep(0, result=""),
    )
    if len(children) <= 1:
        claims = summary_facts.recent_claims(rows, children)
        summary = summary_facts.compatible_summary(summary, claims)
        related = summary_facts.compatible_memories(related, claims)
        general = summary_facts.compatible_memories(general, claims)
    history = []
    for row in rows:
        role = row.get("role")
        text = _private_text(row.get("text"), children, _MESSAGE_CHARS)
        if role in {"user", "ai"} and text and text.casefold() not in {"[图片]", "[圖片]", "[image]"}:
            history.append({"speaker": "Caregiver" if role == "user" else "Nuri", "text": text})
    seen: set[str] = set()
    ranked = _memory_text(related, children, seen, _RELEVANT_MEMORY_CHARS)
    recent = _memory_text(general, children, seen, _GENERAL_MEMORY_CHARS if ranked else
                          _RELEVANT_MEMORY_CHARS + _GENERAL_MEMORY_CHARS)
    requirements = family_store.reconcile_context_with_child_profile(standing, children)
    return {
        "standing_considerations": _private_text(requirements, children, _STANDING_CHARS),
        "saved_memories": "\n".join(part for part in (ranked, recent) if part),
        "chat_summary": _private_text(family_store.reconcile_context_with_child_profile(summary, children),
                                      children, _SUMMARY_CHARS),
        "recent_chat": history,
    }


async def load_context(
    sb, uid: str, session_id: str | None, load_owned_session, *,
    share_profile: bool = False, share_context: bool = True, budget_seconds: float = 2.25,
    receipt: dict | None = None,
) -> str:
    if sb is None or (session_id and load_owned_session is None):
        return ""
    context: dict = {}
    try:
        async with asyncio.timeout(budget_seconds):
            if session_id:
                await load_owned_session(session_id, uid, sb)
            # Save the confirmed profile before optional retrieval, so a
            # history setting, slow memory read or missing chat cannot erase it.
            if share_profile:
                profile, children = await family_store.load_profile(uid)
                context["confirmed_profile"] = _confirmed_profile(profile, children)
            if share_context:
                privacy = await stores.get_privacy(uid, fail_closed=True)
                allow_history = (
                    not privacy.get(stores.PRIVACY_STORAGE_UNAVAILABLE)
                    and privacy.get("allow_history_training") is True
                )
                if allow_history:
                    if share_profile:
                        # Only a permitted history read needs the internal IDs.
                        children = await family_store.load_children(uid, include_ids=True)
                        context["confirmed_profile"] = _confirmed_profile(profile, children)
                    else:
                        profile, children = await family_store.load_profile(uid, include_child_ids=True)
                        context["confirmed_profile"] = _profile_text(profile, children)
                    if len(children) > 1:
                        context["child_stage"] = "；".join(
                            f"孩子{i}：{age}" for i, child in enumerate(children[:3], 1)
                            if (age := family_store.stage_label(str(child.get("birth_date") or "")[:10]))
                        )
                    else:
                        context["child_stage"] = family_store.safe_child_recommendation_context(children)["child_age_context"]
                    context.update(await _history_context(sb, uid, session_id, children))
                    if receipt is not None:
                        receipt["roster_context"] = family_plans.roster_stamp(uid, children)
    except HTTPException as exc:
        if exc.status_code == 404:
            raise
    except Exception:
        # Continue with independently confirmed facts. Error details may
        # include private values and do not belong in provider or server logs.
        pass
    return json.dumps(context, ensure_ascii=False, separators=(",", ":")) if any(context.values()) else ""
