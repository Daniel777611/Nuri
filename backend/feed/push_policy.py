"""International Alpha: decide what may be recommended, separately from retrieval.

A decision is per person, child and local day. Store only categorical evidence
and an opaque scope in the existing private query JSON, never on a public card.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
import re
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone

import anyio

from backend import runtime
from backend.feed import family_queries as fq
from backend.nuri_core import family_store

VERSION = "family-push-v2"
TABLES = {"daily_post": "daily_post_cards", "daily_video": "daily_video_cards"}
# Each can otherwise leak back through the other, e.g. a night-feed video.
SLEEP = frozenset({"sleep", "weaning"})
PROBLEM_ONLY = SLEEP | {"picky_eating", "tantrums", "separation", "parent_mood", "sick"}
FOOD = frozenset({"solids", "picky_eating", "meals"})
MEAL = re.compile(r"备餐|食谱|菜谱|食譜|備餐|辅食|meal prep|recipe[s]?", re.I)
QUICK = re.compile(r"没时间|沒有時間|时间少|双职工|省时|快手|简单快速|很忙|忙碌|quick|busy|little time", re.I)
BRIEF = re.compile(r"短时间|下班|十分钟|10\s*分钟|碎片时间|short on time|ten minutes|10 minutes", re.I)
GENTLE = re.compile(r"温和教养|温柔教养|溫柔教養|不想让.{0,6}哭|gentle parenting|no cry", re.I)
SLEEP_CONTENT = re.compile(r"夜醒|睡眠|入睡|夜奶|小睡|午睡|哄睡|訓睡|训睡|\b(?:sleep\w*|nap[s]?|night feeds?|night wak\w*|bedtime)\b", re.I)


def enabled() -> bool:
    return runtime.alpha_features_available()


def catalog_mode() -> str:
    """Use both independent sources only on the confirmed Alpha test target."""
    from backend.nuri_core import reviewed_content
    from backend.feed import supply_catalog

    if not enabled():
        return "search"
    from backend.feed import reader_delivery
    if reader_delivery.enabled():
        return "reviewed"
    configured = (os.getenv("NURI_PUSH_CATALOG") or "").strip().lower()
    reviewed_flag = os.getenv("NURI_REVIEWED_CONTENT_ENABLED")
    reviewed_ready = supply_catalog.enabled() or reviewed_content.enabled()
    if configured == "reviewed" or not configured and reviewed_flag == "1":
        return "reviewed" if reviewed_ready else "unavailable"
    if configured == "dual":
        return "dual" if reviewed_ready else "search"
    if configured or reviewed_flag is not None:
        return "search"  # Explicit alternative or opt-out never enables a private source.
    if reviewed_content.enabled():
        return "reviewed"
    return "dual" if supply_catalog.enabled() else "search"


def fits(text: str, months: int | None) -> bool:
    from backend.feed.push_age import age_allows
    return age_allows(text, months)


def _digest(values) -> str:
    return hashlib.sha256(json.dumps(values, ensure_ascii=False, sort_keys=True, default=str).encode()).hexdigest()


def scope(uid, child_id):
    return _digest([uid, child_id or "household"])


def topic_ids(text: str) -> set[str]:
    ids = set(fq.needs_in(text))
    if SLEEP_CONTENT.search(text):
        ids.add("sleep")
    if MEAL.search(text):
        ids.add("meals")
    return ids


def related(topics):
    result = set(topics)
    if result & SLEEP:
        result.update(SLEEP)
    if fq.INTEREST_ID in result:
        result.add("meals")
    if result & FOOD:
        result.update(FOOD)
    return result


def card_text(card):
    fields = ("title", "display_title", "description", "key_points", "post_topic",
              "headline", "question", "situation", "excerpt", "summary")
    edition = card.get("_edition") or {}
    return "\n".join(str(v) for v in [
        *(card.get(k) for k in fields), *(card.get("takeaways") or []),
        *(s.get("title") for s in card.get("sources") or [] if isinstance(s, dict)),
        edition.get("podcast_script"),
        *(b.get(k) for b in edition.get("blocks", []) for k in ("heading", "chapter_title", "text")),
    ] if v)


def eligible_text(plan, text):
    return not eligibility_issue(plan, text)


def eligibility_issue(plan, text):
    """Bounded diagnostics only: never put the copy or the family context into a trace."""
    if not fits(text, plan.age_months):
        return "适龄检查未通过"
    if plan.blocked & topic_ids(text):
        return "命中不再推荐的话题"
    # A generic developmental topic must not smuggle in sleep interventions.
    if plan.need_id not in SLEEP and SLEEP_CONTENT.search(text):
        return "非睡眠选题混入睡眠指导"
    if plan.style == "gentle" and re.search(r"哭声免疫|哭聲免疫|cry it out|ferber|extinction", text, re.I):
        return "不符合家庭偏好的引导方式"
    return ""


def scoped_inputs(children, child_id, texts, memories):
    if len(children) <= 1:
        rows = [r for r in memories if not r.get("child_id") or str(r["child_id"]) == child_id]
        return texts, rows
    def target(text):
        named = family_store.child_mentions(text, children)
        return str(named[0].get("id")) if len(named) == 1 else ""
    return ([t for t in texts if target(t) == child_id],
            [r for r in memories if str(r.get("child_id") or target(str(r.get("value") or ""))) == child_id])


def current_inputs(context, now):
    # Signals from different conversations can arrive in different order.
    # Old conversations cannot manufacture fresh interest indefinitely.
    entries = []
    for item in context.get("messages") or []:
        if item.get("role") != "user" or not item.get("text"):
            continue
        when = moment(item.get("created_at")) if item.get("created_at") else now
        if when and now - timedelta(days=30) <= when <= now + timedelta(minutes=5):
            entries.append((when, item["text"]))
    return [t for _, t in sorted(entries, key=lambda pair: pair[0])]


def moment(raw):
    try:
        dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
        return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


@dataclass
class History:
    rejected: set = field(default_factory=set)
    recent: list = field(default_factory=list)
    preferred: set = field(default_factory=set)
    muted: set = field(default_factory=set)

    def cooldown(self, plan, uid, day, ignore=None):
        topics = related({plan.need_id})
        if topics & self.muted:
            return True
        for kind, row_id, sent, subject, previous in self.recent:
            if ignore == (kind, row_id) or subject and subject != scope(uid, plan.child_id):
                continue
            if topics & previous and timedelta(0) <= day - sent < timedelta(days=3):
                return True
        return False


async def history(sb, uid, day, now, *, learn):
    """Same-account card history. A skip is not a dislike. Never share these filters."""
    def feedback():
        return sb.table("push_content_states").select(
            "item_id,kind,title,disliked,saved,reason_ids,updated_at"
        ).eq("user_id", uid).eq("active", True).order("updated_at", desc=True).limit(100).execute().data

    def cards(table):
        return sb.table(table).select("id,day,query").eq("user_id", uid).eq(
            "status", "ready").gte("day", (day - timedelta(days=30)).isoformat()).order(
            "day", desc=True).limit(32).execute().data

    states, *batches = await asyncio.gather(
        anyio.to_thread.run_sync(feedback),
        *(anyio.to_thread.run_sync(cards, table) for table in TABLES.values()))
    if not all(isinstance(rows, list) for rows in [states, *batches]):
        raise ValueError("Push state unavailable")
    history = History()
    by_id = {}
    for kind, batch in zip(TABLES, batches):
        for row in batch:
            decision = (row.get("query") or {}).get("decision") or {}
            topic = decision.get("topic")
            if topic:
                pair = (kind, str(row["id"]))
                by_id[pair] = topic
                history.recent.append((*pair, date.fromisoformat(row["day"]), decision.get("scope"), {topic}))
    for item in states:
        pair = item["kind"], str(item["item_id"])
        t = moment(item.get("updated_at"))
        topics = {by_id[pair]} if pair in by_id else topic_ids(item.get("title") or "")
        if item.get("disliked"):
            history.rejected.add(pair)
            days = 3 if "not_now" in (item.get("reason_ids") or []) else 30
            if t and now - timedelta(days=days) <= t and not set(item.get("reason_ids") or []) & {
                "wrong_language", "format_mismatch", "source_not_useful", "too_long", "too_commercial"
            }:
                history.muted.update(topics)
        elif learn and item.get("saved") and t and now - timedelta(days=30) <= t:
            history.preferred.update(topics)
    return history


def _variants(text, topic):
    """Only fixed public vocabulary goes to a shared search, not family quotes."""
    if topic == "meals":
        if QUICK.search(text):
            return "quick", "简单 快手 备餐 食谱", "quick meal prep recipes"
        return "menu", "一周 食谱 搭配", "weekly meal ideas"
    if topic in {"dad_bonding", "play"} and BRIEF.search(text):
        return "brief", "十分钟 亲子游戏 陪玩", "quick parent child play ideas"
    if topic in {"discipline", "tantrums", "sleep", "weaning", "separation"} and GENTLE.search(text):
        return "gentle", "温和教养", "gentle parenting"
    return "", "", ""


def sleep_signal(t: str) -> bool:
    return bool(re.search(r"睡眠问题|睡不|夜醒|入睡难|哄睡难|夜奶|断奶|戒奶|夜間醒|睡眠困|睡眠倒退|睡不好|小睡.{0,4}(难|短)|并觉|併覺|夜里醒|半夜醒|失眠|(?:需要|想要|请给).{0,6}睡眠(?:建议|帮助|方案)|sleep (issues?|problems?|regression|help|training|advice)|can.t sleep|won.t sleep|night wak|night feeds?|wean|nap transition", t, re.I))


def personalize(plan, uid, children, rows, texts, standing, state, day, ignore):
    from backend.feed import daily_post as dp

    topic = plan.need_id
    if not topic or topic == "interest" or plan.age_months is None:
        return False
    target = next((c for c in children if str(c.get("id") or "") == plan.child_id), None)
    if not target:
        return False
    need = fq.NEEDS_BY_ID.get(topic)
    if need and not fq._fits_age(need, plan.age_months):
        return False
    local, memories = scoped_inputs(children, plan.child_id, texts, rows)
    blocked = fq.suppressed_needs(user_texts=local, memories=memories, standing=standing)
    if len(children) > 1:
        # Don't attribute an unscoped positive signal to every sibling, but
        # honor a parent's household stop, even when a child isn't named.
        unscoped = [s for s in texts if not family_store.child_mentions(s, children)]
        blocked |= fq.suppressed_needs(user_texts=unscoped)
    plan.blocked = frozenset(related(blocked | state.muted))
    if (ignore and ignore in state.rejected) or topic in plan.blocked or state.cooldown(plan, uid, day, ignore):
        return False
    # A developmental window, registration checkbox or a route label in
    # isolation is not evidence of a problem. Require a current signal.
    evidence = set()
    for t in local:
        evidence.update(topic_ids(t))
    for r in memories:
        if r.get("category") in {"concern", "child_state", "preference"}:
            evidence.update(topic_ids(str(r.get("value") or "")))
    if topic in PROBLEM_ONLY and topic not in evidence and plan.reason != "behavior":
        return False
    if topic in SLEEP and not any(
        sleep_signal(t)
        for t in [*local, *(str(r.get("value") or "") for r in memories if r.get("category") in {"concern", "child_state"})]
    ) and plan.reason != "behavior":
        return False
    details = "\n".join([*local, *(str(r.get("value") or "") for r in memories)])
    style, zh, en = _variants(details, topic)
    plan.style = style
    if need:
        zh, en = (need.words_zh + " " + zh).strip(), (need.words_en + " " + en).strip()
    # Exact month even when reusing a shared source pool.
    cn, eng = dp._age_words(plan.age_months)
    plan.query_zh = f"{cn} 宝宝 {zh} 宝妈"
    plan.query_en = f"{eng} {en} moms"
    plan.shared_search = True
    plan.decision = {
        "policy": VERSION, "topic": topic, "scope": scope(uid, plan.child_id),
        "context": _digest([uid, target, sorted(standing), plan.age_months, style, plan.basis]),
        "reason": plan.reason, "style": style, "evidence": plan.why,
    }
    return True


async def plan_options(uid, children, profile, day, now, context, locale, standing, *, ignore=None):
    from backend.feed import daily_post as dp

    if context.get("state") == "unavailable" or not children:
        return []
    personal = bool(context.get("external_research_allowed")) and context.get("state") != "privacy_off"
    texts, rows, topics = [], [], []
    if personal:
        texts = current_inputs(context, now)
        rows, topics = await asyncio.gather(
            family_store.load_memory_snapshot(uid), dp.recent_route_topics(uid, now=now))
        # An old concern must not keep creating a problem; stable restrictions
        # are loaded separately. Retain negative evidence for stopped topics.
        rows = [r for r in rows if r.get("category") not in {"concern", "child_state"}
                or (moment(r.get("last_confirmed_at") or r.get("updated_at")) or now)
                >= now - timedelta(days=30) or fq.suppressed_needs(memories=[r])]
    state = await history(runtime.get_supabase(), uid, day, now, learn=personal)
    ranked = []
    for child in children:
        kid = str(child.get("id") or "")
        months = family_store.age_in_months(child.get("birth_date"), on=day)
        if not kid or months is None or months < 0:
            continue
        local, specific = scoped_inputs(children, kid, texts, rows)
        periods, live = dp.period_signals(children, specific, day, child=child)
        needs = fq.rank_needs(
            months=months, profile=profile, memories=specific, topics=topics if len(children) == 1 else [],
            user_texts=local, standing=standing, personal=personal,
            period_needs=periods, confirmed_needs=live)
        if months >= 6 and any(MEAL.search(s) for s in local):
            meal = fq.Candidate(fq.Need("meals", "家庭食谱", "family recipes", "食谱", "recipes", (6, 216)))
            meal.add("chat")
            needs.insert(0, meal)
        for cand in fq.rotate_lead(needs, day):
            if cand.is_interest or "fallback" in cand.sources:
                continue
            plan = dp.plan_for_need(cand, months, locale, pool_only=True, child_id=kid)
            if not personalize(plan, uid, children, rows, texts, standing, state, day, ignore):
                continue
            plan.decision["personal"] = personal
            direct = bool(local and plan.need_id in topic_ids(local[-1]))
            ranked.append((direct, cand.score + int(plan.need_id in state.preferred), plan))
    ranked.sort(key=lambda x: (x[0], x[1]), reverse=True)
    return [p for _, _, p in ranked[:dp.PROFILE_PLANS + int(personal)]]


def receipt(plan, card):
    if not plan or not plan.decision:
        return {}
    return {"decision": {**plan.decision, "selected": bool(card),
                         "source": plan.source, "review": plan.review}}


async def current(uid, row, kind, day, now):
    """Never overwrite an old ID. Withhold its proactive placement if it became stale."""
    from backend.feed import daily_post as dp, signals
    from backend.nuri_core import reviewed_content
    from backend.feed import reader_delivery

    if kind == "daily_post" and "_edition" in (row.get("card") or {}):
        from backend.feed import editorial, editorial_art, editorial_quality
        edition = row["card"]["_edition"]
        if (not editorial.valid_edition(edition, row["card"].get("sources"))
                or editorial_quality.problem(edition, edition.get("template"), row["card"].get("locale") or "zh-CN")
                or editorial_art.checked(edition) is None
                or any(dp.is_blocked(s["url"]) for s in row["card"].get("sources", []))):
            return False
    elif kind == "daily_post" and not (row.get("card") or {}).get("reader_ref"):
        from backend.feed import editorial
        if editorial.enabled() and (row.get("card") or {}).get("format") == "summary":
            return False
    if kind == "daily_post" and reader_delivery.enabled() and not (row.get("card") or {}).get("reader_ref"):
        return False  # legacy history stays readable; do not re-offer it as a new reviewed edition

    decision = (row.get("query") or {}).get("decision") or {}
    mode = catalog_mode()
    if (decision.get("policy") != VERSION or not decision.get("selected")
            or str(row.get("day")) != day.isoformat() or not row.get("card")
            or mode == "unavailable"
            or (mode != "dual" and reviewed_content.enabled() != bool(decision.get("review")))
            or (decision.get("source") == "mixed" and mode != "dual")):
        return False
    profile, children = await family_store.load_profile(uid, include_child_ids=True)
    ctx = await signals.load_recent_main_chat(uid)
    standing = await dp.recommendation_standing(uid, children, ctx)
    options = await plan_options(uid, children, profile, day, now, ctx,
                                 row["card"].get("locale") or "zh-CN", standing, ignore=(kind, str(row["id"])))
    for plan in options:
        if not all(plan.decision[k] == decision.get(k) for k in ("scope", "context", "topic", "personal")):
            continue
        if not eligible_text(plan, card_text(row["card"])):
            continue
        if decision.get("review") and not await review_current(decision, plan, row["card"], now):
            continue
        return True
    return False


async def catalog():
    from backend.feed import supply_catalog
    from backend.nuri_core import reviewed_content
    mode = catalog_mode()
    if mode == "unavailable":
        return []
    if mode == "search":
        return None
    if supply_catalog.enabled():
        try:
            return await anyio.to_thread.run_sync(supply_catalog.fetch)
        except Exception:
            return []
    if reviewed_content.enabled():
        try:
            return await anyio.to_thread.run_sync(reviewed_content.fetch_available)
        except Exception:
            return []
    return [] if mode == "reviewed" else None


def reviewed(rows, plan, locale, now, types):
    from backend.nuri_core import reviewed_content
    terms = fq.NEEDS_BY_ID.get(plan.need_id)
    query = f"{terms.words_zh} {terms.words_en}" if terms else "食谱 备餐 recipes"
    return reviewed_content.select(
        [r for r in rows if r.get("content_type") in types
         and str(r.get("canonical_url") or "").startswith("https://")
         and eligible_text(plan, f"{r.get('title_zh') or ''}\n{r.get('summary_zh') or ''}")],
        query, age_months=plan.age_months, language=locale, now=now, top_k=12)


def review_ref(row):
    return _digest([str(row["content_id"]), row["version_no"], row["review_id"], row["canonical_url"]])


async def review_current(decision, plan, card, now):
    if "reader_ref" in card:
        from backend.feed import reader_delivery
        if not reader_delivery.enabled():
            return False
        row = await reader_delivery.lookup(ref=card["reader_ref"])
        try:
            dto = reader_delivery.projection(row, card["reader_ref"]["content_id"],
                                             card.get("push_template", "U1"), card.get("locale"))
        except (ValueError, KeyError, TypeError):
            return False
        if tuple(decision.get("review") or ()) != (review_ref(row),):
            return False
        if not eligible_text(plan, "\n".join(b["text"] for b in dto["blocks"])):
            return False
    rows = await catalog()
    if not rows:
        return False
    refs = {review_ref(r) for r in reviewed(rows, plan, card.get("locale"), now, {"U1", "U2", "U4"})}
    return set(decision["review"]) <= refs


async def care_allowed(uid, text, now, *, day=None):
    """No new inference call. An expired/closed issue cannot trigger follow-up copy."""
    from backend.feed import signals
    ctx = await signals.load_recent_main_chat(uid)
    if ctx.get("state") == "unavailable":
        raise ValueError("Missing push context")
    if not ctx.get("external_research_allowed") or ctx.get("state") == "privacy_off":
        return False
    texts = current_inputs(ctx, now)
    if not texts:
        return False
    rows = await family_store.load_memory_snapshot(uid)
    blocked = fq.suppressed_needs(user_texts=texts, memories=rows)
    topics = topic_ids(text)
    if fq.INTEREST_ID in blocked or topics & related(blocked):
        return False
    # A general check-in need not refer to a concern. Specific problem
    # follow-ups must still be grounded in the parent's recent words.
    if topics & PROBLEM_ONLY - topic_ids(" ".join(texts)):
        return False
    if text:
        on = day or now.date()
        if not fits(text, None):
            _, children = await family_store.load_profile(uid, include_child_ids=True)
            if len(children) != 1 or not fits(text, family_store.age_in_months(
                    children[0].get("birth_date"), on=on)):
                return False
        if topics:
            state = await history(runtime.get_supabase(), uid, on, now, learn=True)
            if topics & related(state.muted):
                return False
    return True


async def activities_for(sb, uid, items, day, now):
    """After event-day age and location checks, respect current family interests."""
    from backend.feed import signals

    if not items or not enabled():
        return items
    ctx = await signals.load_recent_main_chat(uid)
    if ctx.get("state") == "unavailable":
        raise ValueError("Missing activity context")
    personal = bool(ctx.get("external_research_allowed"))
    texts = current_inputs(ctx, now) if personal else []
    rows = await family_store.load_memory_snapshot(uid) if personal else []
    history_state = await history(sb, uid, day, now, learn=personal)
    closed = fq.suppressed_needs(memories=rows, user_texts=texts)
    if fq.INTEREST_ID in closed:
        return []
    blocked = related(closed | history_state.muted)
    wanted = topic_ids(" ".join(texts[-8:])) | history_state.preferred
    matches = []
    for item in items:
        if ("local_activity", str(item["id"])) in history_state.rejected:
            continue
        topics = topic_ids(card_text(item))
        if topics & blocked or (topics & SLEEP and not wanted & SLEEP):
            continue
        matches.append((len(wanted & topics), item))
    return [item for _, item in sorted(matches, key=lambda entry: -entry[0])]


async def queued_allowed(sb, uid, data, event, day, now):
    from backend.feed import daily_post as dp
    from backend.feed import daily_video as dv
    from backend.nuri_core import care_notifications as care

    if data.get("kind") == care.KIND_CARE:
        return await care_allowed(uid, f"{event.get('title') or ''} {event.get('body') or ''}", now, day=day)
    for kind, store in (("daily_post", dp.DailyPostStore), ("daily_video", dv.VideoStore)):
        rid = data.get(kind + "_id")
        if not rid:
            continue
        row = await anyio.to_thread.run_sync(lambda: store(sb).load_by_id(uid, rid))
        if not row or row.get("status") != "ready" or dp.is_blocked(row.get("source_url") or ""):
            return False
        if kind == "daily_video" and not await dv.card_available(row.get("card") or {}):
            return False
        return await current(uid, row, kind, day, now)
    return data.get("kind") not in {care.KIND_DAILY_POST, care.KIND_DAILY_VIDEO}
