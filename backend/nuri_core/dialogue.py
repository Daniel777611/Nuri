"""3 对话与主动模型 — 生成与规划，优化沟通策略.

The layer that decides how the reply is said, and what it raises that the
parent did not ask about. It is also where the point of the whole exercise
lands: the system prompt stops being a document somebody edits and becomes the
render of a directive set.

A directive is a row — a sentence, a condition, a weight, a source. This module
loads the ones on file, keeps the ones whose condition matches this turn,
multiplies them by what the outcome model learned, sorts, and renders. Changing
what NURI says is then an insert, scoped to the families and situations it
should apply to, and reversible by flipping `active`.

Not every directive is an order. `mode` splits them into the handful that hold
for every turn and the rest, which render under a heading that says to pick the
one or two that fit and leave the others alone — and which a per-turn cap trims
to that size. The distinction is not decoration: nineteen style rules injected
whole as 必须遵守 got satisfied one at a time, so a turn that needed "how old is
she?" came back with a numbered question list, a bulleted checklist and an
emoji. A rule set is only advice if the prompt says so and if it is short
enough to weigh. See nuri_style_rules_selection.sql for the row-by-row reading.

Section order is a latency decision as much as an editorial one. OpenAI caches
the longest identical prefix across calls, so blocks are emitted most-stable
first: a per-turn block placed early truncates the cache to whatever precedes
it. The always-on directives and the profile barely move between turns; the
conditional directives, retrieved rules and fetched sources go last.
"""

from __future__ import annotations

import asyncio
import hashlib
import time
from typing import Optional, Sequence

from backend.nuri_core.contracts import (
    DialoguePlan,
    Directive,
    EvidenceDecision,
    FamilyState,
    LearnedPolicy,
)
from backend import runtime
from backend.nuri_core import context_budget
from backend.nuri_core.ports import CorePorts
from backend.nuri_core.safety import SafetyVerdict

DIRECTIVES_TABLE = "nuri_directives"
STYLE_RULES_TABLE = "nuri_style_rules"

#: Operator rows this build overrides by id, applied as they load. None retires
#: the row; a dict replaces those fields. These started as the 20261217010000
#: migration overrides. Alpha's inquiry and language now deliberately differ
#: from that migration; don't remove them just because the migration ran.
_INQUIRY = (
    "紧急安全情况先处理。只想倾诉就听，不追问。需要区分哪个孩子却不确定时，只问是哪位；"
    "考虑改变却没说缘由时，第一次只问是什么让他开始考虑改变。不要先分析、列举猜测或提前建议。"
    "已经问过或对方不愿说，就基于已知条件帮他判断，不换个说法再问。"
    "明确要完成任务时直接交付；只有缺少会改变答案的关键信息时才问一件。"
)
_LANG = (
    "优先按家长明确指定的语言和格式回答，其次跟随本轮提问的语言和文字，沿用他已经用过的词"
    "（他说「辅食」就说「辅食」，说「副食品」就说「副食品」），也尊重他所在地区的说法，不要纠正他。"
    "一句话太短看不出简繁时，看他之前的消息和资料里的写法；都看不出来时，才用台湾习惯的繁体中文用词："
    "副食品、托婴、汤匙、试敏、月龄。"
)
_INFANT_FEEDING = (
    "家长提到配方奶的费用、冲泡或快断供，或者想用辅食来省奶时，有三件事必须自己说出来，不能让家长自己推断。"
    "一、配方奶按罐子上的比例冲，绝对不要多加水稀释——比例变了，宝宝拿到的营养和水分都不对。"
    "二、一岁前辅食不能替代现在的主要奶量：让他摸汤匙、舔一口是在练习，不是在省奶。"
    "三、说清楚什么时候不要再自己扛：奶粉快断供，可以联系 WIC、儿科或当地 211；"
    "奶量明显下降、尿量变少、精神变差或持续喝不下，直接联系儿科，不要等申请结果。"
    "家长因为费用而焦虑时，先承接一句，再把这三件事放进本来就要给的做法里，不要另起一段说教。"
    "一般的辅食、奶量、吃饭问题不提这三件事。"
)
STYLE_RULE_OVERRIDES: dict[str, Optional[dict]] = {
    "style-warmth-02": None,
    "style-validate-01": None,
    "style-warmth-04": None,
    "style-inquiry-01": {"rule": _INQUIRY},
    "style-lang-01": {"rule": _LANG},
    "style-infant-feeding-guardrails-01": {
        "rule": _INFANT_FEEDING,
        "applies_when": {"topics": ["配方", "奶粉", "冲泡", "费用", "WIC", "断供"]},
    },
}

#: Directives are operator-authored and global, so one cache serves every
#: family. This is the block the linear pipeline re-fetched on every turn for
#: every user, and it changes a few times a week.
DIRECTIVES_TTL_S = 120.0
DIRECTIVES_LIMIT = 200

_cache: tuple[list[Directive], float] | None = None

#: How many advisory directives may reach one prompt, per bucket. Nineteen
#: must-follow style rules is what produced the register this cap exists to
#: undo: the model satisfied them one at a time, so every reply arrived with a
#: numbered question list, a bulleted checklist and an emoji whether or not the
#: turn called for any of it. Three unconditional plus three that this turn's
#: facts actually selected is the size a person can hold while writing one
#: reply. Must-follow directives are never trimmed — there are meant to be two
#: or three of them, and if that stops being true the answer is to demote some.
ALWAYS_ADVISORY_LIMIT = 3
CONDITIONAL_ADVISORY_LIMIT = 3

#: How many of the leading sections hold still while one family talks: the
#: operator rules, the profile, the standing memories, the summary.
STABLE_SECTION_COUNT = 4

HEADINGS = {
    "always": "运营团队根据实际反馈提炼的回复规则，必须遵守：",
    "profile": "这位家长的基本情况（来自注册信息）：",
    "standing": (
        "这个家庭现在的状况和限制（家长在之前的对话里说过，长期有效）。"
        "每一条建议、每一个推荐都不能与之冲突；与注册信息或更早的记忆不一致时，以这里为准："
    ),
    "state": "这次对话到目前为止（摘要）：",
    "memory": "关于这位家长的长期信息（已确认，可直接使用，不用重新确认）：",
    "card": "本次对话相关内容：",
    "conditional": "这一轮额外适用的规则（根据家庭情况和话题命中，同样必须遵守）：",
    "advisory": (
        "以下是同事在真实咨询里做过、而且有效的做法，供你参考，不是清单：\n"
        "- 只挑这一轮真的用得上的一两条，用不上就整条不用，"
        "不要为了都照顾到而把它们塞进同一则回复\n"
        "- 与上面的沟通原则、安全约束冲突时，一律以上面为准\n"
        "- 对象或目标不明时只厘清必要缺口，不编造需求；出现危急或医疗讯号时，"
        "先给紧急建议，不要先追问"
    ),
    "safety": "安全与责任约束，高于以上全部：",
}


def clear_cache() -> None:
    global _cache
    _cache = None


async def load_directives(ports: CorePorts) -> list[Directive]:
    """Fetch the operator-authored directive set.

    Reads two tables on purpose. `nuri_directives` is the new conditional
    store; `nuri_style_rules` is where every rule distilled from a `#fix`
    already lives, and those keep working unchanged — they load as
    unconditional directives, which is exactly how the old always-on block
    behaved. Nothing has to be migrated for this pipeline to match the current
    output, and a rule can be narrowed later by moving one row.
    """
    global _cache
    if runtime.direct_replies():
        return []  # A legacy cache entry must not re-enable operator rules.
    if _cache and _cache[1] > time.monotonic():
        return _cache[0]

    sb = ports.supabase()
    directives: list[Directive] = []

    if sb:
        # Two independent tables, so two concurrent reads. Serial here would
        # double the one stage that every turn pays for and that the cache
        # only spares 119 turns out of 120.
        conditional, style = await asyncio.gather(
            _load_conditional(sb, ports), _load_style_rules(sb, ports),
        )
        directives.extend(conditional)
        directives.extend(style)
    if not directives:
        # No Supabase, or neither table exists yet. Fall back to the port,
        # which returns the same joined block the linear pipeline used.
        directives.extend(_from_block(await ports.style_rules()))

    _cache = (directives, time.monotonic() + DIRECTIVES_TTL_S)
    return directives


async def _load_conditional(sb, ports: CorePorts) -> list[Directive]:
    try:
        res = await ports.to_thread(
            lambda: sb.table(DIRECTIVES_TABLE)
            .select("id,layer,kind,text,priority,weight,applies_when,source")
            .eq("active", True)
            .order("priority", desc=True)
            .limit(DIRECTIVES_LIMIT)
            .execute()
        )
        rows = getattr(res, "data", None) or []
    except Exception as e:
        # Expected until four_model_migration.sql has been run.
        print(f"[warn] dialogue: {DIRECTIVES_TABLE} unavailable: {type(e).__name__}: {e}")
        return []
    out = []
    for row in rows:
        text = str(row.get("text") or "").strip()
        if not text:
            continue
        out.append(Directive(
            id=str(row.get("id")),
            text=text,
            layer=str(row.get("layer") or "dialogue"),
            kind=str(row.get("kind") or "style"),
            priority=int(row.get("priority") or 0),
            weight=float(row.get("weight") if row.get("weight") is not None else 1.0),
            applies_when=row.get("applies_when") or {},
            source=str(row.get("source") or "authored"),
        ))
    return out


async def _load_style_rules(sb, ports: CorePorts) -> list[Directive]:
    """Load the style-rule rows as directives, selection metadata included.

    `select("*")` rather than a column list on purpose: `mode`, `priority` and
    `applies_when` arrive with nuri_style_rules_selection.sql, and a deployment
    that has not run it yet must keep working. Naming the new columns would
    turn that into a query error and cost the turn every rule; asking for the
    row and reading what is there keeps it answering.

    What an unmigrated deployment gets is not the old behaviour, and the
    difference is worth stating: with no `mode` column every row reads as
    advisory, so instead of nineteen must-follow rules the prompt carries the
    three most recent as advice. That is the safer of the two wrong answers —
    a `#fix` is one reviewer's note about one reply, and nineteen of those
    promoted to must-follow is the thing that went wrong — but "three most
    recent" is recency, not judgement. Run the migration.
    """
    try:
        res = await ports.to_thread(
            lambda: sb.table(STYLE_RULES_TABLE)
            .select("*")
            .eq("active", True)
            .order("created_at", desc=True)
            .limit(50)
            .execute()
        )
        rows = getattr(res, "data", None) or []
    except Exception as e:
        print(f"[warn] dialogue: {STYLE_RULES_TABLE} unavailable: {type(e).__name__}: {e}")
        return []
    out = []
    for row in rows:
        rid = str(row.get("id"))
        if rid in STYLE_RULE_OVERRIDES:
            patch = STYLE_RULE_OVERRIDES[rid]
            if patch is None:
                continue
            row = {**row, **patch}
        text = str(row.get("rule") or "").strip()
        if not text:
            continue
        weight = row.get("weight")
        out.append(Directive(
            id=f"style:{row.get('id')}",
            text=text,
            layer="dialogue",
            kind=str(row.get("category") or "style"),
            mode="must" if row.get("mode") == "must" else "advisory",
            priority=int(row.get("priority") or 0),
            weight=float(weight if weight is not None else 1.0),
            applies_when=row.get("applies_when") or {},
            source="fix",
        ))
    return out


def _from_block(block: str) -> list[Directive]:
    """Recover directives from the legacy joined string.

    Ids are hashes of the text rather than row ids, so the outcome model can
    still address them — a weight learned this way survives as long as the
    wording does, which is the right lifetime for it.
    """
    out = []
    for line in (block or "").splitlines():
        text = line.lstrip("-• ").strip()
        if not text:
            continue
        digest = hashlib.sha256(text.encode("utf-8")).hexdigest()[:12]
        out.append(Directive(id=f"style:{digest}", text=text, source="fix"))
    return out


def plan(
    *,
    family: FamilyState,
    evidence: EvidenceDecision,
    policy: LearnedPolicy,
    verdict: SafetyVerdict,
    directives: Sequence[Directive],
    card_block: str = "",
    state_block: str = "",
    history_window: int = context_budget.RECENT_MESSAGES,
    turn_count: int = 0,
    turn_instruction: str = "",
    reply_mode: str = "",
    suppress_proactive: bool = False,
) -> DialoguePlan:
    """Assemble the turn. Pure — every input is already resolved.

    Being pure is what makes the comparison the branch exists for possible: the
    same family, evidence and policy must produce the same prompt every time,
    or the two pipelines cannot be told apart from their outputs.
    """
    facts = {
        **family.facts(),
        "risk_tier": verdict.tier,
        "topic": evidence.topic,
        # Turn shape, not family fact. "Name the institution" is only advice
        # when the reply will carry citations; "ask how the parent themselves
        # is doing" only lands once the conversation has somewhere to stand.
        "has_sources": bool(evidence.sources_block),
        "has_internal": bool(evidence.internal_block),
        "is_medical": verdict.tier in ("medical", "crisis", "emergency"),
        "turns": turn_count,
    }

    applicable = policy.weigh([d for d in directives if d.matches(facts)])
    applicable.extend(policy.weigh([d for d in policy.directives if d.matches(facts)]))
    # Safety is not weighted and not learnable. A gate a bad month of signals
    # could switch off is not a gate.
    safety_directives = list(verdict.directives)

    # Two splits, not one. must/advisory decides which heading a directive is
    # rendered under and therefore how hard the model tries to satisfy it;
    # unconditional/conditional decides where in the prompt it sits, and that
    # is a cache decision — the unconditional block is byte-identical across
    # all traffic, so it has to stay above the first thing that moves.
    always = [d for d in applicable if not d.applies_when and d.mode != "advisory"]
    advisory_always = [d for d in applicable if not d.applies_when and d.mode == "advisory"]
    conditional = [d for d in applicable if d.applies_when and d.mode != "advisory"]
    advisory_cond = [d for d in applicable if d.applies_when and d.mode == "advisory"]
    for bucket in (always, advisory_always, conditional, advisory_cond):
        _sort(bucket)
    # Only the advisory buckets are capped. The conditional must-follow bucket
    # carries the outcome model's negative-topic gate, and a gate that a busy
    # turn can push off the end of a list is not a gate either.
    if verdict.tier != "none":
        reply_mode = ""
    advisory = [] if reply_mode else (
        advisory_always[:ALWAYS_ADVISORY_LIMIT]
        + advisory_cond[:CONDITIONAL_ADVISORY_LIMIT]
    )

    if verdict.minimal_context:
        # An emergency reply is one instruction long. Everything else in the
        # prompt is something for the model to weigh against "call 911".
        return DialoguePlan(
            sections=((HEADINGS["safety"], _render(safety_directives)),),
            directives=tuple(safety_directives),
            proactive="",
            history_window=min(history_window, 6),
        )

    # A due follow-up is a nicety. Raising 副食品 in the middle of a medical
    # question reads as not having listened, so the proactive channel closes
    # as soon as the turn carries any risk at all.
    proactive = family.follow_up_block if verdict.tier == "none" and not (suppress_proactive or reply_mode) else ""

    memory = family.memory_block
    if proactive:
        # Appended to the memory block rather than given a heading of its own:
        # both answer "what does NURI already know about this family", and a
        # separate section invites the model to work through it as a checklist.
        memory = f"{memory}\n\n{proactive}" if memory else proactive

    # Ordered most stable first. The first three hold still while one family
    # talks — operator rules are global, the profile changes when a birthday
    # passes, the summary a few times per conversation — so `stable_sections`
    # below marks the seam the prefix cache can reach. Memory moved after them
    # because it is now re-ranked against each question rather than fetched by
    # recency, which makes it per-turn content.
    sections: list[tuple[str, str]] = [
        (HEADINGS["always"], _render(always)),
        (HEADINGS["profile"], family.profile_block),
        # Changes only when a memory extraction writes a constraint, so it sits
        # inside the cached prefix with the profile.
        (HEADINGS["standing"], family.standing_block),
        (HEADINGS["state"], state_block),
        ("本轮对象与任务（家长当前说法优先于旧记忆）：", turn_instruction),
        (HEADINGS["memory"], memory),
        (HEADINGS["card"], card_block),
        (HEADINGS["conditional"], _render(conditional)),
        # Below the cache seam because half of it is selected by this turn's
        # facts, and after the must-follow blocks so that "以上为准" in its own
        # heading points at text the model has already read.
        (HEADINGS["advisory"], _render(advisory)),
        ("", evidence.internal_block),
        (HEADINGS["safety"], _render(safety_directives)),
        # Last, and after the internal rules on purpose: external pages are the
        # weakest tier of context NURI has, and the block itself says so.
        ("", evidence.sources_block),
    ]

    return DialoguePlan(
        sections=tuple((h, b) for h, b in sections if b),
        directives=tuple(always + conditional + advisory + safety_directives),
        proactive=proactive,
        reply_mode=reply_mode,
        history_window=history_window,
        # always + profile + standing + state: everything above `memory` in
        # the list, counted after empty sections drop out of `sections`.
        stable_sections=sum(1 for _, b in sections[:STABLE_SECTION_COUNT] if b),
    )


def _sort(directives: list[Directive]) -> None:
    """Highest priority first, then heaviest.

    Deliberately not tie-broken by id: Python's sort is stable, so directives
    of equal standing keep the order they were loaded in, which is the order
    the operator authored them in. Sorting equal rules by a hashed id would
    scramble a hand-ordered rule set for no gain — the load order is already
    deterministic, so the prompt prefix is still stable across turns.
    """
    directives.sort(key=lambda d: (-d.priority, -d.weight))


def _render(directives: Sequence[Directive]) -> str:
    return "\n".join(d.render() for d in directives)
