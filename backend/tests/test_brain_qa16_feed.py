"""Real Alpha For You request with synthetic account signals only."""
import asyncio
from unittest.mock import AsyncMock

import pytest
from backend import main, runtime
from backend.feed import delivery, signals, push_policy as policy
from backend.feed.query_fixtures import born_months_ago
from backend.nuri_core import family_store


@pytest.fixture
def feed(monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(runtime, "get_supabase", lambda: None)
    monkeypatch.setattr(runtime, "content_research_oai", None)
    monkeypatch.setattr(family_store, "load_profile", AsyncMock(return_value=({}, [])))
    monkeypatch.setattr(family_store, "load_memory_snapshot", AsyncMock(return_value=[]))
    monkeypatch.setattr(main.core_outcome_store, "get_events", AsyncMock(return_value=[]))
    monkeypatch.setattr(policy, "history", AsyncMock(return_value=policy.History()))
    monkeypatch.setattr(delivery, "attach_recommendation_snapshots", AsyncMock())

    def call(*lines, locale="zh-CN", state=None, count=3, age=None):
        if age is not None:
            family_store.load_profile.return_value = ({}, [
                dict(id="kid", birth_date=born_months_ago(age))])
        ctx = dict(state=state or ("ready" if lines else "no_history"),
                   preferred_locale=locale, session_id="session", external_research_allowed=True,
                   messages=[dict(role="user", text=t) for t in lines])
        monkeypatch.setattr(signals, "load_recent_main_chat", AsyncMock(return_value=ctx))
        return asyncio.run(main.get_personalized_feed(
            count=count, presentation="category_cards", uid="synthetic"))
    return call


@pytest.mark.parametrize("lines", [
    (), ("没有睡眠问题，孩子开始走路了",), ("夜醒多，入睡难", "睡眠已经正常"),
    ("之前聊过睡眠",), ("No sleep problems",),
])
def test_no_issue_is_not_a_request_for_sleep(feed, lines):
    result = feed(*lines)
    cards = result["items"]
    assert "sleep" not in {c["topic"] for c in cards}
    assert len({c["topic"] for c in cards}) == len(cards) >= 2
    assert all(c["resource_readiness"] == "ready" for c in cards)
    assert len({r["url"] for c in cards for r in c["resources"]}) == 2 * len(cards)
    assert result["matched_topic"] != "sleep"


def test_real_sleep_request_is_not_blanket_blocked(feed):
    items = feed("没有睡眠问题", "最近又开始夜醒，入睡难，请给睡眠建议", age=14)["items"]
    assert items[0]["topic"] == "sleep"
    assert len([i for i in items if i["topic"] == "sleep"]) == 1


def test_off_alpha_keeps_three_lane_research_contract(feed, monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    items = feed("孩子夜醒很多，哄睡难")["items"]
    assert [i["topic"] for i in items] == ["sleep"] * 3
    assert [i["content_category"] for i in items] == list(main.CONTENT_CATEGORIES)


@pytest.mark.parametrize("locale", ["zh-CN", "zh-TW", "en"])
@pytest.mark.parametrize("age", [6, 13, 14, 30, 55])
def test_age_locale_and_no_repeat(feed, age, locale):
    items = feed("孩子没有睡眠问题。", locale=locale, age=age)["items"]
    assert 1 <= len(items) <= 3
    assert len({i["topic"] for i in items}) == len(items)
    assert "sleep" not in {i["topic"] for i in items}
    assert len({r["url"] for i in items for r in i["resources"]}) == 2 * len(items)
    for item in items:
        assert item["resource_pair_complete"]
        for r in item["resources"]:
            assert policy.fits(r["title"] + " " + (r.get("description") or ""), age)


def test_memory_correction_and_feedback_overrule_old_match(feed):
    family_store.load_memory_snapshot.return_value = [
        dict(category="child_state", value="现在睡眠已经正常", child_id="kid")]
    policy.history.return_value = policy.History(
        rejected={("learning_card", "learn_language_milestones")})
    items = feed("夜醒、入睡难，需要建议", age=14)["items"]
    assert items and not {"sleep", "language"}.intersection(i["topic"] for i in items)


def test_authorization_failures_and_no_tracking(feed):
    assert not feed(state="unavailable")["items"]
    family_store.load_profile.assert_not_awaited()
    policy.history.assert_not_awaited()
    feed(state="privacy_off")
    family_store.load_memory_snapshot.assert_not_awaited()
    policy.history.side_effect = TimeoutError()
    assert not feed("睡眠问题", age=14)["items"]


def test_suppressed_topic_from_earlier_child_cannot_leak(feed):
    family_store.load_memory_snapshot.return_value = [
        dict(category="child_state", value="没有睡眠问题", child_id="removed")]
    result = feed("孩子夜醒很多，哄睡难", age=14, count=1)
    assert [r["topic"] for r in result["items"]] == ["sleep"]
    assert result["matched_topic"] == "sleep"


@pytest.mark.parametrize("age", [13, 14])
def test_featured_articles_open_matching_detail(feed, monkeypatch, age):
    monkeypatch.setattr(delivery, "record_resource_delivery", AsyncMock())
    items = feed("目前没有睡眠问题", age=age)["items"]
    assert len(items) >= 2
    for item in items:
        detail = asyncio.run(main.get_card_detail(
            item["id"], uid="synthetic", content_category=item["content_category"]))
        assert detail["id"] == item["id"]
        assert detail["delivery_title"] == item["delivery_title"]
        assert {r["url"] for r in detail["resources"]} == {r["url"] for r in item["resources"]}


def test_legacy_snapshot_must_not_reinsert_a_duplicate(feed):
    async def replace_pair(uid, items, context):
        assert len(items) >= 2
        items[1]["resources"] = [dict(resource, url=resource["url"] + "#other")
                                 for resource in items[0]["resources"]]
        return items
    delivery.attach_recommendation_snapshots.side_effect = replace_pair
    items = feed("目前没有睡眠问题", age=14)["items"]
    urls = [r["url"].partition("#")[0] for i in items for r in i["resources"]]
    assert len(urls) == len(set(urls)) >= 2


def test_closed_topics_do_not_fall_back_to_supplements(feed):
    assert feed("不要再推送任何内容", age=14)["items"] == []
