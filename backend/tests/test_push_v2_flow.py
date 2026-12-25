"""End-to-end policy checks. Synthetic rows only; no model, search, or devices."""
import asyncio
import json
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from backend.feed import daily_post as dp, daily_video as dv, daily_summary, signals
from backend.feed import push_policy as policy
from backend.nuri_core import family_store, reviewed_content

NOW = datetime(2026, 12, 19, 18, tzinfo=timezone.utc)
DAY = NOW.date()
UID = "synthetic"
OLD = "Gentle Sleep Strategies for Older Babies 6–12 Months"
GOOD = "Sleep tips for 13–18 months"


class Query:
    def __init__(self, rows):
        self.rows = list(rows)
        self.owner = None

    def select(self, *_):
        return self

    def eq(self, key, value):
        if key == "user_id":
            self.owner = value
        self.rows = [r for r in self.rows if r[key] == value]
        return self

    def gte(self, key, value):
        self.rows = [r for r in self.rows if r[key] >= value]
        return self

    def order(self, *args, **kwargs):
        return self

    def limit(self, n):
        self.rows = self.rows[:n]
        return self

    def execute(self):
        assert self.owner == UID
        return SimpleNamespace(data=self.rows)


@pytest.fixture
def home(monkeypatch):
    db = {dp.TABLE: [], dv.TABLE: [], "push_content_states": []}
    sb = SimpleNamespace(table=lambda name: Query(db[name]))
    ctx = dict(state="ready", external_research_allowed=True, preferred_locale="en", messages=[])
    kids = [dict(id="a", nickname="小甲", birth_date="2025-10-01")]
    profile = {"top_concerns": ["sleep"]}
    memories = []

    def chat(*messages):
        ctx["messages"] = [dict(role="user", text=s, created_at=NOW.isoformat()) for s in messages]

    def plans():
        return asyncio.run(dp.plans_for_today(UID, kids, profile, DAY, NOW, context=ctx,
                                               locale="en", standing=[], budget_left=True))

    def generate():
        return asyncio.run(dv._generate(UID, kids, profile, DAY,
                                        SimpleNamespace(recent_urls=lambda *_: set()), NOW))

    async def find(plan, *args):
        if plan.need_id != "sleep":
            return []
        return [dv.Candidate("abcdefghijk", OLD, "", "en"), dv.Candidate("01234567890", GOOD, "", "en")]

    def pick(candidates, **kwargs):
        assert all(c.title != OLD for c in candidates)
        return dict(candidate=candidates[0], display_title=candidates[0].title, channel="example",
                    speaker_kind="unknown")

    monkeypatch.setattr(policy, "enabled", lambda: True)
    monkeypatch.setattr(policy.runtime, "get_supabase", lambda: sb)
    monkeypatch.setattr(signals, "load_recent_main_chat", AsyncMock(return_value=ctx))
    monkeypatch.setattr(family_store, "load_profile", AsyncMock(return_value=(profile, kids)))
    monkeypatch.setattr(family_store, "load_memory_snapshot", AsyncMock(return_value=memories))
    monkeypatch.setattr(dp, "recent_route_topics", AsyncMock(return_value=["睡眠", "睡眠问题"]))
    monkeypatch.setattr(dp, "recommendation_standing", AsyncMock(return_value=[]))
    monkeypatch.setattr(dp, "has_search_budget", AsyncMock(return_value=True))
    monkeypatch.setattr(dv, "find_candidates", find)
    # The synthetic IDs in this policy fixture never leave the test process.
    monkeypatch.setattr(dv.video_availability, "available", AsyncMock(return_value=True))
    monkeypatch.setattr(dv, "pick_video", pick)
    monkeypatch.setattr(dv, "write_key_points", lambda *_: "")
    monkeypatch.setattr(dv, "SCORE_MODE", "llm")
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    return SimpleNamespace(**locals())


@pytest.mark.parametrize("closed", [
    "我家小孩没有睡眠问题，但是还经常给我推睡眠问题", "睡得很好", "夜醒已经没有了",
    "睡眠正常", "睡眠问题解决了", "不要再推荐睡眠", "No sleep problems", "He sleeps well",
])
def test_no_sleep_problem_beats_memory_profile_and_route(home, closed):
    home.chat("以前睡不好", closed)
    home.memories.append(dict(category="concern", key="sleep", value="孩子夜醒"))
    assert not policy.SLEEP.intersection(p.need_id for p in home.plans())
    assert home.generate()[0] is None
    assert not asyncio.run(policy.care_allowed(UID, "Sleep tips", NOW))


def test_no_problem_inferred_from_old_or_assistant_only_signals(home):
    home.chat("sleep problems")
    home.ctx["messages"][0]["created_at"] = (NOW - timedelta(days=32)).isoformat()
    home.ctx["messages"].append(dict(role="assistant", text="Sleep problems?"))
    home.memories.append(dict(category="concern", value="夜醒", updated_at=(NOW - timedelta(days=45)).isoformat()))
    assert not any(p.need_id in policy.SLEEP for p in home.plans())


def test_corrected_need_resumes_but_must_pass_exact_age_before_and_after_pick(home, monkeypatch):
    home.chat("睡眠没问题", "小甲最近又夜醒，需要睡眠帮助")
    card, plan = home.generate()
    assert card["title"] == GOOD and plan.age_months == 14
    assert "14 month" in dv.video_queries(plan)[1] and "14个月" in plan.query_zh
    assert "小甲" not in json.dumps(policy.receipt(plan, card), ensure_ascii=False) + plan.query_zh
    monkeypatch.setattr(dv, "write_key_points", lambda *_: "For 6–12 months")
    assert home.generate()[0] is None


@pytest.mark.parametrize("stop", [
    "别再给我推睡眠内容了", "不用再给我推睡眠了", "麻煩不要再給我推薦睡眠文章",
    "睡眠相关的文章就别推了", "停止推送睡眠内容", "Stop recommendations about sleep",
    "Please don’t send me sleep tips", "请暂停给我推荐睡眠视频",
    "我不需要你再推睡眠了", "Stop all recommendations about sleep",
])
def test_selective_stop_rechecks_queue_and_keeps_unrelated_service(home, stop):
    home.chat("孩子最近睡眠有问题，反复夜醒")
    card, plan = home.generate()
    home.db[dv.TABLE].append(dict(id="queued", user_id=UID, day=DAY.isoformat(), status="ready",
                                  card=card, query=policy.receipt(plan, card)))
    home.chat("孩子最近睡眠有问题，反复夜醒", stop, "最近想看学步和走路的内容")
    assert any(p.need_id == "walking" for p in home.plans())
    assert not asyncio.run(policy.queued_allowed(
        home.sb, UID, {"daily_video_id": "queued"}, {}, DAY, NOW))
    assert not asyncio.run(policy.care_allowed(UID, "Sleep tips", NOW))
    assert asyncio.run(policy.care_allowed(UID, "Walking tips", NOW))
    items = [{"id": 1, "title": "Sleep workshop"}, {"id": 2, "title": "Walking games"}]
    assert asyncio.run(policy.activities_for(home.sb, UID, items, DAY, NOW)) == items[1:]


@pytest.mark.parametrize("resume", ["恢复推送睡眠内容", "Resume recommendations about sleep"])
def test_scoped_resume_cannot_reenable_everything(home, resume):
    home.chat("停止所有推送", resume, "孩子刚学走路")
    assert home.plans() == []
    assert not asyncio.run(policy.care_allowed(UID, "Walking tips", NOW))


@pytest.mark.parametrize("reply", [
    "别恢复推送", "暂时不要恢复所有推荐", "Please don’t resume recommendations",
    "Do not restart all recommendations", "Resume recommendations about astronomy",
])
def test_negation_or_unknown_topic_is_not_permission_to_restart(home, reply):
    home.chat("关闭全部推送", reply, "孩子学步")
    assert home.plans() == []


@pytest.mark.parametrize("stop", [
    "孩子走路之后请暂停所有推送", "睡眠好了请停止所有推送",
    "睡眠好了别再给我推任何内容了",
    "Sleep is fine so stop all notifications", "Please stop all recommendations",
])
def test_explicit_all_stop_wins_over_incidental_topic(home, stop):
    home.chat(stop, "喜欢学步游戏")
    assert home.plans() == []
    home.chat(stop, "请恢复所有推送", "正在学步")
    assert any(p.need_id == "walking" for p in home.plans())


def test_topic_restart_preserves_other_optouts(home):
    home.chat("孩子夜醒", "别再推睡眠", "不要推荐学步", "恢复推送睡眠内容")
    topics = {p.need_id for p in home.plans()}
    assert "sleep" in topics and "walking" not in topics


def test_removed_video_blocked_between_selection_and_dispatch(home, monkeypatch):
    home.chat("最近经常夜醒")
    card, plan = home.generate()
    assert card and plan
    row = dict(id="removed", user_id=UID, day=DAY.isoformat(), status="ready", card=card,
               query=policy.receipt(plan, card))
    home.db[dv.TABLE].append(row)
    monkeypatch.setattr(dv.video_availability, "available", AsyncMock(return_value=False))
    assert not asyncio.run(policy.queued_allowed(home.sb, UID, {"daily_video_id": "removed"}, {}, DAY, NOW))


def test_cached_and_queued_rechecked_after_change(home):
    home.chat("孩子睡眠没有改善，还是经常夜醒")
    card, plan = home.generate()
    row = dict(id="row", user_id=UID, day=DAY.isoformat(), status="ready", card=card,
               query=policy.receipt(plan, card))
    home.db[dv.TABLE].append(row)

    def deliver():
        return asyncio.run(policy.queued_allowed(home.sb, UID, {"daily_video_id": "row"}, {}, DAY, NOW))

    assert deliver()
    assert "sleep" not in {p.need_id for p in home.plans()}
    home.chat("孩子没有睡眠问题")
    assert not deliver()
    home.chat("孩子经常夜醒")
    home.kids[0]["birth_date"] = "2026-01-01"
    assert not deliver()
    home.kids[0]["birth_date"] = "2025-10-01"
    home.ctx["external_research_allowed"] = False
    assert not deliver()
    home.ctx["external_research_allowed"] = True
    row["query"] = {}
    assert not deliver()


def test_multiple_children_and_global_stop(home):
    home.kids.append(dict(id="b", nickname="小乙", birth_date="2026-02-12"))
    home.chat("小甲没有睡眠问题", "小乙最近又夜醒，需要睡眠帮助")
    plans = home.plans()
    assert [(p.child_id, p.age_months) for p in plans if p.need_id == "sleep"] == [("b", 10)]
    home.chat("小乙最近又夜醒", "别再推了")
    assert home.plans() == []
    assert not asyncio.run(policy.activities_for(home.sb, UID, [{"id": 1, "title": "Games"}], DAY, NOW))


def test_quick_recipes_follow_actual_request_not_old_concerns(home):
    home.chat("小甲家里很忙，想要快手食谱")
    plan = home.plans()[0]
    assert plan.need_id == "meals" and "quick meal" in plan.query_en
    assert "小甲" not in plan.query_zh
    assert not policy.eligible_text(plan, "夜奶和辅食")


def test_feedback_window_and_account_isolation(home):
    home.chat("最近夜醒")
    muted = dict(user_id="other", active=True, kind="daily_post", item_id="other-post",
                 title="Sleep", disliked=True, reason_ids=["not_now"], updated_at=NOW.isoformat())
    home.db["push_content_states"].append(muted)
    assert "sleep" in {p.need_id for p in home.plans()}
    muted.update(user_id=UID)
    assert "sleep" not in {p.need_id for p in home.plans()}
    muted.update(updated_at=(NOW - timedelta(days=4)).isoformat())
    assert "sleep" in {p.need_id for p in home.plans()}
    muted.update(reason_ids=["not_relevant"])
    assert "sleep" not in {p.need_id for p in home.plans()}
    muted.update(reason_ids=["too_long"])
    assert "sleep" in {p.need_id for p in home.plans()}


def test_activity_veto_and_declined_item(home):
    home.chat("睡眠问题已解决，想和孩子玩游戏")
    home.db["push_content_states"].append(dict(user_id=UID, active=True, kind="local_activity",
        item_id="3", title="A", disliked=True, updated_at=NOW.isoformat()))
    items = [dict(id="1", title="Sleep class"), dict(id="2", title="Games"), dict(id="3", title="A")]
    assert asyncio.run(policy.activities_for(home.sb, UID, items, DAY, NOW)) == [items[1]]


def test_shared_article_cannot_bypass_age(home, monkeypatch):
    plan = home.plans()[0]
    source = SimpleNamespace(url="https://example.org/post", text="6 to 12 months", title="Activities")
    monkeypatch.setattr(daily_summary, "shared_summary", AsyncMock(return_value={"sources": [source]}))
    assert not asyncio.run(daily_summary.summary_for(plan, "en", set(), now=NOW))


def test_reviewed_video_revocation_no_search_fallback(home, monkeypatch):
    home.chat("最近经常夜醒")
    when = NOW - timedelta(days=1)
    rows = [dict(content_type="U4", title_zh=GOOD, summary_zh="Sleep", topic_key="sleep",
                 language_code="en", age_min_months=13, age_max_months=18,
                 canonical_url="https://www.youtube.com/watch?v=01234567890",
                 valid_from=when, verified_at=when, reviewed_at=when, review_id=1,
                 verification_id=1, content_id="v", version_no=1)]
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    monkeypatch.setattr(reviewed_content, "fetch_available", lambda: rows)
    monkeypatch.setattr(dv, "find_candidates", AsyncMock(side_effect=AssertionError("no fallback")))
    card, plan = home.generate()
    assert card["title"] == GOOD and plan.source == "reviewed"
    row = dict(id="v", card=card, query=policy.receipt(plan, card), day=DAY.isoformat())
    assert asyncio.run(policy.current(UID, row, "daily_video", DAY, NOW))
    rows[0]["valid_until"] = NOW
    assert not asyncio.run(policy.current(UID, row, "daily_video", DAY, NOW))
    assert not home.generate()[0]


def test_private_and_unknown_context(home):
    home.chat("宝宝夜醒")
    home.ctx.update(state="privacy_off", external_research_allowed=False)
    assert "sleep" not in {p.need_id for p in home.plans()}
    family_store.load_memory_snapshot.assert_not_called()
    dp.recent_route_topics.assert_not_called()
    home.ctx["state"] = "unavailable"
    assert not home.plans()
    home.ctx["state"] = "ready"
    home.kids[0].pop("birth_date")
    assert not home.plans()


@pytest.mark.parametrize("outage", [None, "preferences", "feedback"])
def test_dispatch_stops_before_device_lookup(home, monkeypatch, outage):
    from backend import push_service as service

    home.chat("孩子夜醒")
    card, plan = home.generate()
    row = dict(id="v", user_id=UID, status="ready", day=DAY.isoformat(),
               query=policy.receipt(plan, card), card=card)
    home.db[dv.TABLE].append(row)
    home.chat("孩子没有睡眠问题")
    home.db["notification_preferences"] = [dict(user_id=UID, enabled=True, max_per_day=0)]
    if outage == "preferences":
        del home.db["notification_preferences"]
    if outage == "feedback":
        del home.db["push_content_states"]
    evt = dict(id="e", user_id=UID, type="follow_up", data=dict(kind="daily_video", daily_video_id="v"))
    home.sb.rpc = lambda *_: SimpleNamespace(execute=lambda: SimpleNamespace(data=[evt]))
    monkeypatch.setattr(service, "_SENDERS", {"ios": SimpleNamespace(configured=lambda: True)})
    monkeypatch.setattr(service, "_finish", AsyncMock())
    monkeypatch.setattr(service, "_requeue", AsyncMock())
    results = asyncio.run(service.dispatch_due_notifications(home.sb, now=NOW))
    assert results["claimed"] == 1 and not results["sent"]
    if outage:
        service._finish.assert_not_called()
        service._requeue.assert_awaited_once()
    else:
        service._requeue.assert_not_called()
        service._finish.assert_awaited_once_with(home.sb, "e", "cancelled", "push_context_changed")
