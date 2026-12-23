"""The bus: runs the four subsystems in the order their dependencies allow.

The linear pipeline was one `asyncio.gather` over six context loaders followed
by one prompt concatenation. That is fast enough when every block is needed and
wasteful when they are not, and it offers nowhere to stand if you want to
change what NURI says without editing the prompt.

This runs in three waves, and the wave boundaries are exactly the arrows in the
architecture diagram:

    wave 0  家庭模型 core + Safety Layer          synchronous, no I/O
            The profile row is already in hand, so the family's stage and hard
            constraints — and therefore an emergency — are known before any
            round trip. 家庭状态 is what the knowledge model routes against.

    wave 1  家庭模型 enrich · 知识与决策 · 结果学习 · directive load
            Fully parallel. The expensive family half no longer blocks the
            search, which is the single biggest latency change here.

    wave 2  对话与主动模型                        pure, no I/O
            Everything it needs is resolved, so assembly is deterministic and
            testable.

Never raises. A subsystem that fails contributes nothing and says so in the
trace; the turn still gets a reply, which is the only invariant that matters on
this path.
"""

from __future__ import annotations

import asyncio
import time
from dataclasses import replace
from datetime import datetime, timezone
from typing import Any, Optional, Sequence

from backend.nuri_core import (
    context_budget,
    brain_v2,
    dialogue,
    family,
    family_store,
    knowledge,
    outcome,
    safety,
    summary_facts,
    temporal,
)
from backend.nuri_core.contracts import (
    DialoguePlan,
    EvidenceDecision,
    FamilyState,
    LearnedPolicy,
    TurnBundle,
)
from backend.nuri_core.ports import CorePorts
from backend.nuri_core.provenance import TurnTrace

#: Bumped whenever a change would move replies. Stored on every trace so a
#: regression can be attributed to a version rather than to a date range.
PIPELINE_VERSION = "brain-v2-alpha-p0"


async def run_turn_context(
    *,
    history: Sequence[dict],
    identity_history: Optional[Sequence[dict]] = None,
    user_text: str,
    uid: Optional[str],
    context_hints: dict,
    ports: CorePorts,
    route_turn,
    source_card_id: str = "",
    session_id: str = "",
    history_window: int = context_budget.RECENT_MESSAGES,
    on_route_done=None,
    trace: Optional[TurnTrace] = None,
) -> TurnBundle:
    """Assemble one turn's context through the four subsystems."""
    trace = trace or TurnTrace(version=PIPELINE_VERSION)
    started = time.perf_counter()

    # ── wave 0 ────────────────────────────────────────────────────────────
    with trace.stage("family_core"):
        children = list((context_hints or {}).get("children") or [])
        parent_history = identity_history if identity_history is not None else history
        grounding = brain_v2.ground_turn(parent_history, user_text, children)
        recent_correction = brain_v2.follows_correction(parent_history, user_text, children)
        # Scope the profile *before* computing constraints, age and cache key.
        # Changing only the age leaves the sibling's allergies in the prompt.
        scoped = [grounding.child] if grounding.child else []
        core = family.core({**(context_hints or {}), "children": scoped}, ports, uid)
        target_id = str((grounding.child or {}).get("id") or "")
        skip_recall = grounding.ambiguous or (len(children) > 1 and not target_id)
    with trace.stage("safety"):
        verdict = safety.assess(
            user_text, family=core, is_urgent=ports.is_urgent,
            is_crisis=ports.is_crisis,
            is_caregiver_harm=ports.is_caregiver_harm,
            is_referral=ports.is_referral,
            urgent_category=ports.urgent_category,
            is_handoff=ports.is_emergency_handoff,
            open_emergency=open_emergency(history, ports),
            is_medical=False,
        )
    trace.note(
        risk_tier=verdict.tier,
        age_months=core.age_months,
        constraints=len(core.constraints),
    )

    # ── wave 1 ────────────────────────────────────────────────────────────
    results = await asyncio.gather(
        _stage(trace, "family_enrich", (
            asyncio.sleep(0, result=core) if skip_recall else
            family.enrich(core, ports, target_child_id=target_id if len(children) > 1 else None,
                          query=user_text if ports.settings.get("rank_chat_memories") else None)
        ), core),
        _stage(trace, "outcome", outcome.policy(uid, ports), LearnedPolicy()),
        _stage(trace, "directives", dialogue.load_directives(ports), []),
        _stage(trace, "card", _card(source_card_id, ports), ""),
        # In wave 1 with the rest: a single indexed read, and the reply must
        # never wait on it serially.
        _stage(trace, "state", _state("" if len(children) > 1 or grounding.ambiguous else session_id, ports), ""),
        _stage(
            trace, "knowledge",
            knowledge.decide(
                history, user_text, core, verdict, ports,
                route_turn=route_turn, on_route_done=on_route_done,
            ),
            (EvidenceDecision(risk_tier=verdict.tier), verdict),
        ),
    )
    enriched, policy, directives, card_block, state_block, (evidence, verdict) = results
    if grounding.corrected or recent_correction:
        # The parent's correction is immediate, while extraction/summary
        # updates run later. Keep structural safety constraints but withhold
        # recalled prose for the correction and its immediate follow-up.
        enriched = replace(enriched, memory_block="", follow_up_block="")
        state_block = ""
    elif not skip_recall:
        # A later turn may read a family cache filled before the correction.
        # Never mutate that shared object, mix siblings, or trim standing rules.
        claims = (summary_facts.recent_claims(parent_history, children) if len(children) <= 1
                  else summary_facts.recent_child_claims(parent_history, children).get(target_id, {}))
        if claims:
            state_block = summary_facts.compatible_summary(state_block, claims)
            enriched = replace(
                enriched,
                memory_block=summary_facts.compatible_memories(enriched.memory_block, claims),
                follow_up_block=summary_facts.compatible_summary(enriched.follow_up_block, claims),
            )
    state_block = family_store.reconcile_context_with_child_profile(
        state_block, list(core.child_profiles),
    )

    # Attributed here rather than inside knowledge, so the numbers line up with
    # what the linear pipeline reported under the same names.
    for key, value in (evidence.timings or {}).items():
        trace.timings[key.removesuffix("_ms")] = value
    trace.note(
        family_cache_hit=enriched.cache_hit,
        directives_loaded=len(directives),
        outcome_samples=policy.samples,
        negative_topics=len(policy.negative_topics),
        retrieved=",".join(evidence.retrieved),
        skipped=",".join(f"{k}:{v}" for k, v in (evidence.skipped or {}).items()),
        risk_tier=verdict.tier,
        topic=evidence.topic,
    )

    # ── wave 2 ────────────────────────────────────────────────────────────
    with trace.stage("dialogue"):
        instruction = grounding.instruction()
        if (uid and ports.settings.get("profile_inventory") and verdict.tier == "none"
                and not grounding.corrected and brain_v2.asks_for_family_profile(user_text)):
            # Only the reply sees this roster. Never send a sibling's name,
            # birth date, allergies or notes to the search/routing branch.
            if not children:
                instruction = (
                    "此账号目前没有孩子档案，不代表家里没有孩子。区分聊天所知和档案事实，"
                    "不要从帖子、旧回复猜测年龄或人数。可提示在个人资料中添加孩子，不必再填整份问卷。"
                )
            else:
                instruction = (
                    f"此账号有 {len(children)} 份孩子档案，不等于家庭实际人数。"
                    "按档案逐个回答，区分预产期与生日；已记录的事实不要重问。"
                    "不混用不同孩子的情况。个人资料可编辑，以用户最新更正为准。"
                )
                if len(children) > 1 or not grounding.child:
                    roster = [{k: c.get(k) for k in ("nickname", "birth_date", "gender")} for c in children]
                    enriched = replace(enriched, profile_block=ports.profile_ctx(context_hints or {}, roster))
        reply_mode = ""
        focus = ""
        if verdict.tier == "none":
            reply_mode = brain_v2.conversation_mode(user_text, parent_history)
            focus = brain_v2.reply_focus(user_text, reply_mode)
            if recent_correction and not grounding.corrected:
                focus += "以上一轮家长的纠正为准，不重新假设已被否认的理由。"
        plan = dialogue.plan(
            family=enriched,
            evidence=evidence,
            policy=policy,
            verdict=verdict,
            directives=directives,
            card_block=card_block,
            state_block=state_block,
            history_window=history_window,
            turn_count=sum(
                1 for m in history if (m or {}).get("role") == "user"
            ),
            turn_instruction=instruction + focus,
            reply_mode=reply_mode,
            suppress_proactive=(
                bool(focus) or grounding.ambiguous or grounding.corrected or grounding.direct_task
                or family_store.is_explicit_resolution(user_text)
            ),
        )
    trace.directive_ids = [d.id for d in plan.directives]
    # Attributed by owning subsystem rather than by prompt section: "the family
    # model contributed 900 characters" is the number that decides whether a
    # layer is earning its place, and two sections share the empty heading.
    trace.contributed(
        "family", enriched.profile_block + enriched.standing_block + enriched.memory_block,
    )
    trace.contributed("knowledge", evidence.internal_block + evidence.sources_block)
    trace.contributed("dialogue", _rendered_directives(plan))
    trace.contributed("card", card_block)
    trace.note(directives_applied=len(plan.directives), proactive=bool(plan.proactive))
    trace.mark("context", started)

    return TurnBundle(
        # The legacy-shaped fields, so both pipelines can feed the same reply
        # call and be compared on output rather than on plumbing.
        card=card_block,
        memory=_body(plan, dialogue.HEADINGS["memory"]),
        profile=enriched.profile_block,
        state=state_block,
        # Both style blocks, joined. The legacy field is what the linear
        # pipeline called `style_ctx` and what `_prompt_version` hashes, so it
        # has to mean "the operator rules this turn used" — which is now two
        # sections rather than one.
        style=_style_block(plan),
        internal=evidence.internal_block,
        sources=evidence.sources_block,
        route=evidence.route,
        search_results=evidence.search_results,
        family=enriched,
        evidence=evidence,
        plan=plan,
        policy=policy,
        trace=trace,
    )


async def _stage(trace: TurnTrace, name: str, coro, fallback):
    """Run one subsystem, timed, and never let it take the turn down.

    The fallback is that subsystem's "contributed nothing" value, which is why
    each one is chosen at the call site: an empty `LearnedPolicy` still weighs
    directives correctly, and an empty `EvidenceDecision` still renders a
    prompt. Degradation is per-layer by construction.
    """
    started = time.perf_counter()
    try:
        return await coro
    except Exception as e:
        print(f"[warn] nuri_core: {name} failed: {type(e).__name__}: {e}")
        trace.note(**{f"{name}_error": f"{type(e).__name__}"})
        return fallback
    finally:
        trace.mark(name, started)


async def _state(session_id: str, ports: CorePorts) -> str:
    """The conversation summary carrying everything the recent window drops."""
    if not session_id:
        return ""
    summary, _covered = await ports.conversation_state(session_id)
    return summary or ""


async def _card(source_card_id: str, ports: CorePorts) -> str:
    """The article the parent tapped in from, if any. Skipped entirely for an
    ordinary chat turn — the linear pipeline fetched the generated-card table
    on every turn to render nothing."""
    if not source_card_id:
        return ""
    gen_cards = await ports.gen_cards()
    return ports.card_ctx(source_card_id, gen_cards)


#: How long an emergency stays open without anything new confirming it. This
#: product keeps one continuous conversation per family rather than a session
#: per topic, so a latch with no expiry would answer a feeding question in June
#: with ambulance instructions from an emergency in March. An hour is longer
#: than any dispatch takes and far shorter than that.
_EMERGENCY_OPEN_WINDOW_S = 60 * 60


def open_emergency(
    history: Sequence[dict], ports: CorePorts, now=None,
) -> str:
    """The category of an emergency that is still open, or "".

    Round two asked the gate to outlive the sentence that opened it; round three
    showed it still did not. The first attempt walked back a fixed two user
    turns, and the history it walks includes the turn being answered — so at
    「已经打了」 the window covered that turn and the one before it, and the
    turn that actually opened the emergency fell one place outside. An
    off-by-one, and the sort that a unit test built from the same wrong
    assumption will happily confirm.

    So it no longer counts turns. It reads back to the most recent parent turn
    that tripped the gate and reports what kind it was, which is also what lets
    the handoff turn carry the same reason code as the turns before it. The
    history handed in is already the recent window, and the clock check below
    bounds it the rest of the way.
    """
    for message in reversed(list(history or ())):
        if (message or {}).get("role") != "user":
            continue
        text = str((message or {}).get("text") or "")
        if not ports.is_urgent(text, ""):
            continue
        if not _within_open_window(message.get("created_at"), now):
            return ""
        category = ports.urgent_category(text) if ports.urgent_category else ""
        return category or "other"
    return ""


def _within_open_window(created_at, now=None) -> bool:
    """Recent enough for the emergency to still be running.

    An unreadable or missing timestamp counts as recent. This decides whether a
    turn gets emergency handling, and of the two ways to be wrong, treating a
    stale emergency as live is the one that costs a parent an unnecessary
    sentence rather than a missed one.
    """
    if not created_at:
        return True
    try:
        stamp = temporal.parse_created_at(created_at)
        reference = now or datetime.now(timezone.utc)
        if stamp.tzinfo is None:
            stamp = stamp.replace(tzinfo=timezone.utc)
        return (reference - stamp).total_seconds() <= _EMERGENCY_OPEN_WINDOW_S
    except Exception:
        return True


def _body(plan: DialoguePlan, heading: str) -> str:
    return next((b for h, b in plan.sections if h == heading), "")


def _style_block(plan: DialoguePlan) -> str:
    parts = [
        _body(plan, dialogue.HEADINGS["always"]),
        _body(plan, dialogue.HEADINGS["advisory"]),
    ]
    return "\n".join(p for p in parts if p)


def _rendered_directives(plan: DialoguePlan) -> str:
    return "\n".join(d.text for d in plan.directives)
