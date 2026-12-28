"""Run the actual Alpha planner, writer validation, daily HTTP and pre-send checks.

Only synthetic accounts. Replace DB, model/provider, speech and queue boundaries;
never use an external account, an actual source, the preview app or an APNs device.
"""
import asyncio
import base64
import io
import json
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi.testclient import TestClient
from PIL import Image

from backend import main, llm_usage, push_service as push, runtime
from backend.feed import daily_post as dp, daily_summary as ds, editorial as ed
from backend.feed import push_policy as policy, signals, search_pool
from backend.nuri_core import family_store, reviewed_content
from backend.tests.test_daily_post import _DB

NOW = datetime(2026, 12, 25, 15, tzinfo=timezone.utc)
HOME = "/api/feed/daily-post"
UID = "fixture-reader"
QUOTE = "Take a moment to notice which activity interests the child."


def draft(subtype, intro_art=False):
    blocks = []

    def add(kind, text, indices, chapter=None, title=None, heading=None):
        blocks.append(dict(
            block_id=f"b{len(blocks)}", text=text, kind=kind, chapter_id=chapter,
            chapter_title=title, heading=heading, image_required=kind == "step",
            image_requested=kind == "intro" and intro_art, source_indices=indices,
            evidence_quotes=[dict(source_index=i, quote=QUOTE) for i in indices]))

    add("intro", "Follow the child's attention.", [0])
    if subtype == "visual_steps":
        for i, verb in enumerate(("Notice", "Pause", "Respond", "Repeat")):
            add("step", verb + " during the activity.", [i % 2], heading=verb)
    elif subtype == "quick_tip":
        add("tip", "Leave space for a reply.", [1])
    else:
        for i, title in enumerate(("Attention", "Timing", "A response", "Repetition")):
            for j, verb in enumerate(("Watch", "Wait", "Listen")):
                add("section", verb + " during " + title.lower() + ".", [i % 3],
                    chapter=f"s{i}", title=title if j == 0 else None)
        add("summary", "Try just one change at a time.", [0, 1, 2])
    return dict(subtype=subtype, title="Everyday play", summary="Make room for shared attention.",
                blocks=blocks, podcast_script="Listen and follow along.")


@pytest.fixture
def flow(monkeypatch):
    db = _DB()
    state = SimpleNamespace(db=db, writes=0, images=0, broken=False, draft=None, plans=[])
    ctx = dict(state="ready", preferred_locale="en", external_research_allowed=True, messages=[])
    state.ctx = ctx
    kids = [dict(id="child", nickname="PrivateName", birth_date="2025-10-01")]
    profile = dict(top_concerns=[])
    monkeypatch.setenv("NURI_PUSH_EDITORIAL", "1")
    monkeypatch.delenv("NURI_REVIEWED_CONTENT_ENABLED", raising=False)
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(dp, "enabled", lambda: True)
    monkeypatch.setattr(dp, "_now", lambda: NOW)
    monkeypatch.setattr(push, "_now", lambda: NOW)
    monkeypatch.setattr(family_store, "load_parent_profile", AsyncMock(return_value=profile))
    monkeypatch.setattr(family_store, "load_profile", AsyncMock(return_value=(profile, kids)))
    monkeypatch.setattr(family_store, "load_memory_snapshot", AsyncMock(return_value=[]))
    monkeypatch.setattr(family_store, "load_standing_memories", AsyncMock(return_value=[]))
    monkeypatch.setattr(dp, "recent_route_topics", AsyncMock(return_value=[]))
    monkeypatch.setattr(dp, "has_search_budget", AsyncMock(return_value=True))
    monkeypatch.setattr(signals, "load_recent_main_chat", AsyncMock(return_value=ctx))
    monkeypatch.setattr(llm_usage, "arecord", AsyncMock())
    monkeypatch.setattr(push, "_preferences", lambda *_: {"time_zone": "UTC"})
    monkeypatch.setattr(push.stores, "get_privacy", AsyncMock(return_value={"language": "en"}))
    monkeypatch.setattr(push, "_queue", AsyncMock(side_effect=lambda sb, row: row))
    monkeypatch.setattr(main, "_render_voice_piece", AsyncMock(return_value=b"synthetic"))
    monkeypatch.setattr(ds, "summary_for", AsyncMock(side_effect=AssertionError("unexpected legacy summary")))
    monkeypatch.setattr(ds, "_search", AsyncMock(return_value=[]))

    async def complete(**args):
        content = args["messages"][-1]["content"]
        assert "PrivateName" not in content and UID not in content
        if args["response_format"]["type"] == "json_schema":
            state.writes += 1
            data = state.draft
        else:
            options = json.loads(content)
            if "need" in options[0]:
                state.plans = options
                want_short = state.draft["subtype"] in {"quick_tip", "visual_steps"}
                data = {"indices": [next(i for i, p in enumerate(options)
                        if (ed.reader_template(SimpleNamespace(need_id=p["need"], style=p["style"])) == "U1") == want_short)]}
            else:
                data = {"indices": list(range(len(options)))}
        return SimpleNamespace(usage=None, choices=[SimpleNamespace(
            message=SimpleNamespace(content=json.dumps(data)))])

    async def generate(**_kwargs):
        state.images += 1
        if state.broken:
            raise ValueError("synthetic unavailable image")
        out = io.BytesIO()
        Image.new("RGB", (768, 512), (state.images * 35, 48, 36)).save(out, "JPEG")
        return SimpleNamespace(data=[SimpleNamespace(b64_json=base64.b64encode(out.getvalue()).decode())])

    provider = SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=complete)),
                               images=SimpleNamespace(generate=generate))
    monkeypatch.setattr(runtime, "aoai", SimpleNamespace(with_options=lambda **kw: provider))
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: UID)
    state.client = TestClient(main.app)
    yield state
    state.client.close()
    ds.summary_for.assert_not_awaited()


def home(flow, subtype, intro_art=False):
    flow.draft = draft(subtype, intro_art)
    flow.ctx["messages"] = [dict(role="user", text="想看亲子游戏和学步走路的活动。",
                                 created_at=NOW.isoformat())]

    async def lookup(scope, query, *args, **kw):
        assert kw["shared"] and "PrivateName" not in query
        assert kw["cache_only"] == (not flow.ctx["external_research_allowed"])
        n = 2 if subtype in {"visual_steps", "quick_tip"} else 3
        return [SimpleNamespace(url=f"https://pub{i}.example.org/guide", lang="en",
                                title=f"Guide for {query} {i}", snippet=(QUOTE + " ") * 4) for i in range(n)]

    ds._search.side_effect = lookup
    return flow.client.get(HOME + "?tz=UTC&locale=en").json()


@pytest.mark.parametrize("subtype,art,count,images", [
    ("visual_steps", False, 5, 4), ("quick_tip", False, 2, 0),
    ("experience", True, 14, 1), ("experience", False, 14, 0), ("synthesis", False, 14, 0),
])
def test_actual_daily_route_to_notification_and_reopen(flow, monkeypatch, subtype, art, count, images):
    first = home(flow, subtype, art)
    assert first["state"] == "ready", (first, flow.plans, flow.writes, flow.db.tables.get(dp.TABLE))
    card = first["card"]
    assert card["subtype"] == subtype and len(card["blocks"]) == count
    assert len(card["assets"]) == images == flow.images
    assert "_edition" not in card and "evidence_quotes" not in repr(card)
    detail = HOME + "/" + card["id"]
    assert flow.client.get(HOME + "?tz=UTC&locale=en").json() == first
    assert flow.client.get(detail).json()["card"] == card
    assert flow.writes == 1
    if not images:
        assert card["cover_asset_id"] is None
    if subtype == "visual_steps":
        for step in card["blocks"][1:]:
            assert step["heading"] and step["visual_required"] and len(step["asset_ids"]) == 1
            assert card["read_aloud_text"].splitlines().count(step["heading"]) == 1
        assert len(card["blocks"][2]["citation_ids"]) == 1
    if count == 14:
        assert card["blocks"][-1]["kind"] == "summary"
        assert len(set(card["blocks"][-1]["citation_ids"])) == 3
        assert len({b["section_id"] for b in card["blocks"] if b["kind"] == "section"}) == 4
        assert sum(bool(b["heading"]) for b in card["blocks"]) == 4
        assert card["read_aloud_text"].splitlines().count("Attention") == 1
        if art:
            asset = card["assets"][0]
            assert asset["role"] == "intro_illustration" and asset["block_id"] == "b0"
            assert not card["blocks"][0]["visual_required"]
            assert card["cover_asset_id"] == asset["asset_id"]
    for asset in card["assets"]:
        path = ed.urlsplit(asset["url"]).path
        assert asset["requires_auth"] and "data" not in asset
        assert flow.client.get(path).status_code == 200
        block = next(b for b in card["blocks"] if b["block_id"] == asset["block_id"])
        assert block["asset_ids"] == [asset["asset_id"]]
    for mode, field in (("article", "read_aloud_text"), ("podcast", "podcast_script")):
        payload = dict(locale="en", ai_consent_version=main.community.NURI_AI_CONSENT_VERSION,
                       part=0, daily_post_id=card["id"], narration_mode=mode,
                       content_version=card["content_version"], text=card[field])
        assert flow.client.post("/api/push/narration", json=payload).status_code == 200
        payload["content_version"] = "different"
        assert flow.client.post("/api/push/narration", json=payload).status_code == 409
    event = asyncio.run(push._generate_post_event_impl(flow.db, UID, now=NOW))
    assert event["data"]["daily_post_id"] == card["id"] and flow.writes == 1
    assert asyncio.run(policy.queued_allowed(flow.db, UID, event["data"], event, NOW.date(), NOW))
    assert not asyncio.run(policy.queued_allowed(flow.db, "other", event["data"], event, NOW.date(), NOW))
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "other")
    assert flow.client.get(detail).status_code == 404
    for asset in card["assets"]:
        assert flow.client.get(ed.urlsplit(asset["url"]).path).status_code == 404


def test_optional_intro_missing_is_not_a_step_fallback(flow):
    flow.broken = True
    card = home(flow, "experience", True)["card"]
    assert card["assets"] == [] and card["cover_asset_id"] is None
    assert flow.images == 1 and card["subtype"] == "experience"


def test_broken_required_slot_is_not_delivered(flow):
    flow.broken = True
    assert home(flow, "visual_steps")["state"] == "empty"
    assert flow.images == 4 and flow.writes == 1
    assert asyncio.run(push._generate_post_event_impl(flow.db, UID, now=NOW)) is None
    push._queue.assert_not_awaited()


def test_wrong_role_is_not_served_or_queued(flow):
    card = home(flow, "experience", True)["card"]
    row = flow.db.tables[dp.TABLE][0]
    row["card"]["_edition"]["art"][0]["role"] = "chapter_illustration"
    assert flow.client.get(ed.urlsplit(card["assets"][0]["url"]).path).status_code == 404
    assert flow.client.get(HOME + "/" + card["id"]).status_code == 409
    assert flow.client.get(HOME + "?tz=UTC").json()["state"] == "empty"
    assert not asyncio.run(policy.queued_allowed(flow.db, UID, {"daily_post_id": card["id"]}, {}, NOW.date(), NOW))


def test_history_legacy_summary_reads_without_regeneration(flow):
    flow.db.tables[dp.TABLE] = [dict(user_id=UID, id="older", status="ready", day="2026-12-21",
                                     card=dict(headline="Previously sent", locale="en", format="summary",
                                               takeaways=["A text-only legacy record."]))]
    response = flow.client.get(HOME + "/older")
    assert response.status_code == 200 and response.json()["card"]["headline"] == "Previously sent"
    assert flow.writes == 0 and not ds._search.called


def test_no_permission_cannot_spend_on_search(flow, monkeypatch):
    fetch = AsyncMock()
    spend = AsyncMock()
    monkeypatch.setattr(search_pool.search_budget, "spend", spend)
    assert asyncio.run(search_pool.search("post", "example", "en", fetch, cache_only=True)) == []
    fetch.assert_not_awaited()
    spend.assert_not_awaited()


@pytest.mark.parametrize("flag", [{"preview": True}, {"status": "ready_for_review"},
                                   {"withdrawn": True}, {"reviewFlags": ["specialist_review"]}])
def test_pending_or_withdrawn_never_reoffered(flow, flag):
    card = home(flow, "experience", True)["card"]
    flow.db.tables[dp.TABLE][0]["card"]["_edition"].update(flag)
    assert flow.client.get(HOME + "?tz=UTC").json()["state"] == "empty"
    assert flow.client.get(HOME + "/" + card["id"]).status_code == 404
    assert flow.client.get(ed.urlsplit(card["assets"][0]["url"]).path).status_code == 404
    assert not asyncio.run(policy.queued_allowed(flow.db, UID, {"daily_post_id": card["id"]}, {}, NOW.date(), NOW))


def test_without_research_only_cached_search_and_no_private_model_ranking(flow):
    flow.ctx.update(state="privacy_off", external_research_allowed=False)
    flow.draft = draft("experience")
    # Simulate an empty local cache: stay empty, do not use the old summary.
    state = flow.client.get(HOME + "?tz=UTC").json()
    assert state["state"] == "empty" and not flow.plans and not flow.writes
    assert ds._search.await_count > 0
    assert all(call.kwargs["cache_only"] and call.kwargs["shared"] for call in ds._search.await_args_list)
    family_store.load_memory_snapshot.assert_not_awaited()


def test_chapter_only_is_never_a_cover(flow):
    card = home(flow, "experience", True)["card"]
    stored = flow.db.tables[dp.TABLE][0]["card"]["_edition"]
    stored["art"][0].update(role="chapter_illustration", block_id="b1")
    assert flow.client.get(HOME + "/" + card["id"]).status_code == 409
    # A legacy chapter pin is still readable. Current pins cannot be reassigned.
    stored.pop("art_contract")
    stored["art"][0].pop("binding")
    read = flow.client.get(HOME + "/" + card["id"]).json()["card"]
    assert read["blocks"][1]["asset_ids"] and read["cover_asset_id"] is None
    assert read["content_version"] != card["content_version"]
