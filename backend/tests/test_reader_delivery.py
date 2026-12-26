"""No network, real accounts or notification writes. Exercise actual HTTP and saved references."""
import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from backend import main, push_branches
from backend.feed import daily_post as dp, delivery, push_content, push_feedback, push_policy, reader_delivery as rd
from backend.tests.test_reader_v2 import _u1, _u2


def row(bundle):
    now = datetime.now(timezone.utc)
    return dict(content_id="pool:demo", version_no=1, review_id=2, verification_id=3,
                reviewed_at=now - timedelta(hours=1), verified_at=now-timedelta(hours=2),
                valid_from=now-timedelta(days=1), valid_until=None, age_min_months=10,
                age_max_months=24, risk_level="low", region_code=None, language_code="zh-CN",
                content_type=bundle["document"]["template"], title_zh=bundle["document"]["title"],
                canonical_url="https://example.org/story", publisher_name="Fixture", bundle=bundle)


def test_owned_detail_chat_and_withdrawal(monkeypatch):
    edition = row(_u1())
    user_row = {"id": "day-1", "day": "2026-01-02", "status": "ready",
                "card": {"locale": "zh-CN", "reader_ref": rd._ref(edition)}}
    monkeypatch.setattr(rd, "enabled", lambda: True)
    monkeypatch.setattr(rd, "lookup", AsyncMock(return_value=edition))
    monkeypatch.setattr(rd.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(rd.runtime, "get_supabase", lambda: object())
    monkeypatch.setattr(dp.DailyPostStore, "load_by_id",
                        lambda self, uid, key: user_row if (uid, key) == ("A","day-1") else None)
    monkeypatch.setattr(dp.family_store,"load_parent_profile", AsyncMock(return_value={}))
    owner = ["A"]
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: owner[0])
    route = "/api/feed/daily-post/day-1"
    with TestClient(main.app, raise_server_exceptions=True) as http:
        card = http.get(route).json()["card"]
        assert card["push_template"] == "U1" and card["source_count"] == 2 and "reader_ref" not in card
        assert card["blocks"][2]["asset_ids"] == ["img-2"]
        article = asyncio.run(push_feedback.resolve_reference("A", push_feedback.PushReference(kind="daily_post", item_id="day-1")))
        assert push_branches._snapshot(article)["version"] == card["content_version"]
        assert http.get(route + "?locale=en&translate=true").status_code == 503
        owner[0] = "B"
        assert http.get(route).status_code == 404
        owner[0] = "A"
        monkeypatch.setattr(rd, "lookup", AsyncMock(return_value=None))
        assert http.get(route).status_code == 409
        with pytest.raises(HTTPException):
            asyncio.run(push_feedback.resolve_reference("A", push_feedback.PushReference(kind="daily_post", item_id="day-1")))


def test_shelf_eligible_version_and_open(monkeypatch):
    edition = row(_u2())
    lookup = AsyncMock(return_value=edition)
    monkeypatch.setattr(rd, "enabled", lambda: True)
    monkeypatch.setattr(rd, "lookup", lookup)
    url = edition["canonical_url"]
    assert asyncio.run(rd.shelf_edition(url, "zh-CN", 14))[1]["push_template"] == "U2"
    for months in (None, 9, 25):
        assert asyncio.run(rd.shelf_edition(url, "zh-CN", months)) is None
    assert asyncio.run(rd.shelf_edition("https://example.org/other", "zh-CN", 14)) is None
    card = dict(id="learn_local", recommendation_id="rec_foo", content_category="featured",
                resources=[dict(kind="article",url=url)], locale="zh-CN", reader_ref=rd._ref(edition))
    rendered = asyncio.run(rd.render("learning_card", card))
    assert push_content.enrich("learning_card", rendered) is rendered
    assert len(rendered["source_index"]) == 3 and rendered["blocks"][-1]["kind"] == "summary"
    assert lookup.call_args.kwargs == {"ref":rd._ref(edition)}
    card["resources"] = []
    with pytest.raises(HTTPException):
        asyncio.run(rd.render("learning_card", card))
    with pytest.raises(HTTPException):
        push_content.enrich("learning_card", card)


def test_no_generated_substitute_or_synthetic_review(monkeypatch):
    edition = row(_u1())
    plan = dp.Plan("profile", "test", age_months=14, need_id="play")
    monkeypatch.setattr(push_policy, "reviewed", lambda *a: [edition])
    monkeypatch.setattr(rd, "lookup", AsyncMock(return_value=edition))
    result = asyncio.run(rd.daily_candidate([edition], plan, "zh-CN", set(), [], datetime.now(timezone.utc)))
    assert result["reader_ref"] == rd._ref(edition) and plan.review == (push_policy.review_ref(edition),)
    assert "bundle" not in result
    edition["bundle"]["publication"]["editorial_review"] = "pending"
    assert asyncio.run(rd.daily_candidate([edition], plan, "zh-CN", set(), [], datetime.now(timezone.utc))) is None


def test_unbound_draft_not_in_strict_shelf(monkeypatch):
    monkeypatch.setattr(delivery.stores,"get_snapshot",AsyncMock(return_value=None))
    persist = AsyncMock()
    monkeypatch.setattr(delivery.stores,"persist_snapshots",persist)
    monkeypatch.setattr(rd,"shelf_edition",AsyncMock(return_value=None))
    cards = [{"id":"demo","is_conversation_match":True,"resources":[{"kind":"article","url":"https://example.org/a"}]},
             {"id":"anonymous-default"}]
    asyncio.run(delivery.attach_recommendation_snapshots("synthetic", cards, {"preferred_locale":"zh-CN"},
                                                       reader_shelf=True, reader_months=14))
    assert cards == [] and not persist.await_count


def test_daily_longform_rechecks_publication(monkeypatch):
    edition = row(_u2())
    plan = dp.Plan("profile", "test", age_months=14, need_id="language")
    monkeypatch.setattr(rd, "enabled", lambda: True)
    monkeypatch.setattr(rd, "lookup", AsyncMock(return_value=edition))
    monkeypatch.setattr(push_policy, "reviewed", lambda rows, plan, locale, now, types:
                        [edition] if "U2" in types else [])
    monkeypatch.setattr(push_policy, "catalog", AsyncMock(return_value=[edition]))
    now = datetime.now(timezone.utc)
    card = asyncio.run(rd.daily_candidate([edition], plan, "zh-CN", set(), [], now))
    assert card["push_template"] == "U2"
    dto = asyncio.run(rd.render("daily_post", dict(card, id="r1")))
    assert dto["subtype"] == "experience" and len(dto["blocks"]) == 14
    decision = {"review": list(plan.review)}
    assert asyncio.run(push_policy.review_current(decision, plan, card, now))
    edition["bundle"]["publication"]["editorial_review"] = "pending"
    assert not asyncio.run(push_policy.review_current(decision, plan, card, now))
    with pytest.raises(HTTPException) as error:
        asyncio.run(rd.render("daily_post", dict(card, id="r1")))
    assert error.value.status_code == 409


def test_pinned_shelf_click_cold_cache_owner_and_review(monkeypatch):
    from backend import memstore, stores
    from backend.tests.test_recommendation_snapshots import _SettingsSupabase
    store = _SettingsSupabase()
    monkeypatch.setattr(rd.runtime, "get_supabase", lambda: store)
    monkeypatch.setattr(memstore, "recommendation_snapshots", {})
    monkeypatch.setattr(stores, "RECOMMENDATION_SNAPSHOT_SECRET", "synthetic-fixture-only")
    monkeypatch.setattr(rd.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(rd, "enabled", lambda: True)
    ctx = dict(state="ready", session_id="synthetic-session", preferred_locale="zh-CN",
               context_created_at="2026-12-25T10:00:00+00:00", messages=[])
    cid = "learn_sleep_routine"
    pair = delivery.reviewed_category_resource_pair(main.LEARNING_CONTENT_BY_ID[cid]["resources"], "zh-CN", "authority")
    art = next(r for r in pair if r["kind"] == "article")
    edition = row(_u2())
    edition["canonical_url"] = art["url"]
    monkeypatch.setattr(rd, "lookup", AsyncMock(return_value=edition))
    items = [dict(id=cid, topic="sleep", resources=pair, resource_readiness="ready", resource_pair_complete=True,
                  is_conversation_match=True, content_category="authority")]
    asyncio.run(delivery.attach_recommendation_snapshots("A", items, ctx, reader_shelf=True, reader_months=14))
    assert len(items) == 1 and items[0]["content_version"]
    rec = items[0]
    memstore.recommendation_snapshots.clear()
    assert asyncio.run(stores.get_snapshot("A", rec["recommendation_id"]))["reader_ref"] == rd._ref(edition)
    monkeypatch.setattr(main.feed_signals,"load_recent_main_chat",AsyncMock(return_value=ctx))
    monkeypatch.setattr(main.core_family_store,"attach_child_recommendation_context",AsyncMock())
    monkeypatch.setattr(main.core_outcome_store,"get_events",AsyncMock(return_value=[]))
    monkeypatch.setattr(delivery,"record_resource_delivery",AsyncMock())
    uid = ["A"]
    monkeypatch.setitem(main.app.dependency_overrides, main._opt_uid, lambda: uid[0])
    params = {key: rec[key] for key in ("recommendation_id","content_category","prepared_content_set_id") if rec.get(key)}
    with TestClient(main.app) as http:
        path = "/api/feed/" + cid + "/detail"
        reply = http.get(path, params=params)
        assert reply.status_code == 200, reply.text
        assert reply.json()["content_version"] == rec["content_version"]
        assert reply.json()["blocks"][-1]["kind"] == "summary"
        reference = push_feedback.PushReference(kind="learning_card", item_id=cid, **params)
        resolved = asyncio.run(push_feedback.resolve_reference("A", reference))
        assert push_branches._snapshot(resolved)["version"] == rec["content_version"]
        uid[0] = "B"
        assert http.get(path, params=params).status_code == 404
        uid[0] = "A"
        monkeypatch.setattr(rd,"lookup",AsyncMock(return_value=None))
        assert http.get(path, params=params).status_code == 409
