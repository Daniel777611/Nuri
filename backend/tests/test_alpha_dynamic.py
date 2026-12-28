"""Synthetic boundaries, real Alpha endpoints and owner filtering, no providers."""
from datetime import timedelta
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from backend import main, stores
from backend.feed import daily_post as dp, daily_summary as ds, daily_video as dv, editorial_quality as quality
from backend.feed import push_policy as policy, public_topics
from backend.tests.test_daily_editorial_http import HOME, NOW, QUOTE, UID, draft, flow, home
from backend.tests.test_reviewed_content import _row

RECENT = "/api/feed/recent-readable"
SHELF = "/api/feed/personalized?count=3&presentation=category_cards&tz=America%2FChicago"


def chinese(subtype, title="陪孩子一起探索"):
    result = draft(subtype)
    result.update(title=title, summary="从观察到回应，尊重孩子的节奏。", podcast_script="试着等一等再回应。")
    sections = ["观察", "等待", "倾听", "回应"]
    scenes = ["窗边的树影", "玩具车的轮子", "手中的图画书", "桌边的小木偶"]
    verbs = ["静静看着孩子把手伸向", "把视线也移到", "顺着孩子的手指描述"]
    for i, b in enumerate(result["blocks"]):
        if b["kind"] == "section":
            j = (i - 1) // 3
            if b["chapter_title"]:
                b["chapter_title"] = sections[j]
                b["image_requested"] = True
            scene = scenes[j]
            verb = verbs[(i - 1) % 3]
            b["text"] = (f"在家里练习{sections[j]}时，可以{verb}{scene}，不必马上给出答案。"
                         f"如果孩子对{scene}感兴趣，家长可以{verb}那里，跟着他的节奏玩。"
                         f"当孩子转身离开，就暂停{verb}{scene}的{sections[j]}练习，留意下次他想探索什么。")
        elif b["kind"] == "step":
            b["heading"] = sections[i-1]
            b["text"] = f"尝试{b['heading']}时，先看看孩子有没有注意到{scenes[i-1]}，再等他主动做出选择，跟随他的动作。"
        elif b["kind"] == "intro":
            b["text"] = "在日常活动中，先发现孩子的兴趣，再决定怎样加入游戏，给孩子留出自己尝试的空间。"
        else:
            b["text"] = "从家里熟悉的物品开始，选择彼此舒服的互动方式，在孩子失去兴趣时停下来。"
    return result


def arrange(flow, now, subtype, title):
    flow.ctx.update(preferred_locale="zh-CN", messages=[dict(role="user", text="想看亲子游戏和学步走路的活动。",
                                                            created_at=now.isoformat())])
    flow.draft = chinese(subtype, title)

    async def lookup(scope, query, *args, **kw):
        assert kw["shared"] and UID not in query and "PrivateName" not in query
        return [SimpleNamespace(url=f"https://pub{i}.example.org/{now.day}/{now.hour}", lang="zh",
                                title=f"育儿指南 {query} {i}", snippet=(QUOTE + " ") * 4) for i in range(3)]
    ds._search.side_effect = lookup


def test_daily_local_midnight_and_chapter_art(flow, monkeypatch):
    for index, subtype in enumerate(["visual_steps", "experience"]):
        now = NOW.replace(hour=5, minute=59) + timedelta(minutes=index)
        monkeypatch.setattr(dp, "_now", lambda: now)
        arrange(flow, now, subtype, ["亲子互动练习", "一起探索周围环境"][index])
        assert not quality.problem(flow.draft, "U2" if index else "U1", "zh-CN")
        path = HOME + "?tz=America%2FChicago&locale=zh-CN"
        result = flow.client.get(path).json()
        assert result["state"] == "ready", (result, flow.plans, flow.writes, flow.db.tables[dp.TABLE][-1].get("error"))
        card = result["card"]
        assert card["subtype"] == subtype
        assert len(card["assets"]) == 4
        assert flow.client.get(path).json()["card"] == card
        assert flow.client.get(HOME + "/" + card["id"]).json()["card"] == card
        if index:
            assert card["reading_minutes"] >= 3 and card["cover_asset_id"] is None
            assert [a["block_id"] for a in card["assets"]] == ["b1", "b4", "b7", "b10"]


def test_shelf_local_days_no_refresh_nonce_repeats(flow, monkeypatch):
    flow.ctx.update(preferred_locale="zh-CN", state="no_history")
    monkeypatch.setattr(main.core_outcome_store, "get_events", AsyncMock(return_value=[]))
    monkeypatch.setattr(stores, "RECOMMENDATION_SNAPSHOT_SECRET", "isolated-fixture-only")
    last = set()
    observed = []
    for n in range(3):
        now = NOW.replace(hour=5, minute=59) + timedelta(days=max(n-1, 0), minutes=min(1, n))
        monkeypatch.setattr(dp, "_now", lambda: now)
        result = flow.client.get(SHELF).json()
        cards = result["items"]
        assert result["day"] == f"2026-12-{24+n}"
        observed.append([r["topic"] for r in cards])
        assert flow.client.get(SHELF + "&client_refresh=next").json()["items"] == cards
        keys = set()
        for card in cards:
            assert card["reading_kind"] == "resource_guide" and not card["full_length"]
            assert card["delivery_title"] == next(r["title"] for r in card["resources"] if r["kind"] == "article")
            keys.add(card["topic"])
            keys.update(r["url"] for r in card["resources"])
        assert not last.intersection(keys)
        last = keys
    old = flow.client.get(RECENT + "?category=articles&tz=America%2FChicago").json()
    assert all(observed), observed
    assert old["items"] and old["items"][0]["day"] == ("2026-12-25" if observed[1] else "2026-12-24"), old
    assert UID not in repr(flow.db.tables["app_settings"])


def test_owner_history_no_notification_or_generation(flow, monkeypatch):
    card = home(flow, "experience", True)["card"]
    assert flow.client.get(RECENT).json()["items"] == []
    monkeypatch.setattr(dp, "_now", lambda: NOW + timedelta(days=8))
    for category in ["all", "articles", "podcasts"]:
        r = flow.client.get(RECENT + "?category=" + category)
        assert "no-store" in r.headers["cache-control"]
        item, = r.json()["items"]
        assert item["day"] == card["day"] and item["card"] == card
        assert (item["playback_mode"] == "podcast") == (category == "podcasts")
    assert flow.writes == 1
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "other")
    assert flow.client.get(RECENT).json()["items"] == []
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: UID)
    flow.db.tables[dp.TABLE][0]["card"]["_edition"]["withdrawn"] = True
    assert flow.client.get(RECENT).json()["items"] == []


def test_public_only_no_fake_rank(flow, monkeypatch):
    public = "https://example.org/posted"
    monkeypatch.setattr(public_topics, "datetime", SimpleNamespace(now=lambda _: NOW))
    def reviewed(url, days):
        return _row(canonical_url=url, reviewed_at=NOW - timedelta(days=days),
                    verified_at=NOW - timedelta(days=days, minutes=2),
                    valid_from=NOW - timedelta(days=20), valid_until=None,
                    age_min_months=None, age_max_months=None)
    monkeypatch.setattr(public_topics, "LEARNING_CONTENT_BY_ID", {"p": {"resources": [
        dict(kind="article", title="Published", url=url, display_allowed=True,
             public_display_allowed=True) for url in (public, public+"2")]}})
    monkeypatch.setattr(policy, "catalog", AsyncMock(return_value=[
        reviewed(public+"2", 4), reviewed("https://example.org/private", 1), reviewed(public, 3)]))
    path = "/api/feed/hot-topics"
    result = flow.client.get(path).json()
    assert [r["source_url"] for r in result["items"]] == [public, public+"2"]
    assert not result["popularity_available"] and "private" not in str(result)
    assert flow.client.get(path + "?category=videos").json()["items"] == []
    policy.catalog.return_value = None
    assert not flow.client.get(path).json()["items"]


def test_video_recheck_and_no_translation_or_replacement(flow, monkeypatch):
    monkeypatch.setattr(dv.video_availability, "available", AsyncMock(return_value=True))
    monkeypatch.setattr(dv, "ensure_locale", AsyncMock(side_effect=AssertionError("must not write")))
    vid = "A1234567890"
    row = dict(id="v1", day="2026-12-22", user_id=UID, status="ready",
               card=dict(source_url="https://www.youtube.com/watch?v="+vid, video_id=vid,
                         title="Synthetic video", key_points="Watch together.", locale="en"))
    flow.db.tables[dv.TABLE] = [dict(row, user_id="other", id="v2"), row]
    path = RECENT + "?category=videos"
    result = flow.client.get(path).json()
    assert [i["id"] for i in result["items"]] == ["v1"], result
    dv.video_availability.available.return_value = False
    assert not flow.client.get(path).json()["items"]
    dv.ensure_locale.assert_not_awaited()


def test_known_source_and_rewritten_headline_not_new():
    edition = chinese("experience")
    urls = quality.Recent([dict(source_url="https://example.org/a", evidence=[dict(url="https://example.org/b")],
                                daily_text=quality.key(quality.body(edition)))])
    assert quality.work("https://example.org/b?utm_source=x#new") in urls.works
    assert quality.problem(dict(edition, title="另一个标题"), "U2", "zh-CN", urls) == "repeat_copy"
    edition["blocks"][4]["text"] = edition["blocks"][3]["text"]
    assert quality.problem(edition, "U2", "zh-TW") == "repeat_paragraph"


def test_pinned_edition_only_same_version_and_revoke(flow, monkeypatch):
    from backend.feed import reader_delivery as rd
    from backend.tests.test_reader_delivery import row, _u1
    edition = row(_u1())
    flow.db.tables[dp.TABLE] = [dict(id="p1", user_id=UID, status="ready", day="2026-12-19",
                                     card={"locale": "zh-CN", "reader_ref": rd._ref(edition)})]
    monkeypatch.setattr(rd, "enabled", lambda: True)
    monkeypatch.setattr(rd, "lookup", AsyncMock(return_value=edition))
    detail = flow.client.get(HOME + "/p1").json()["card"]
    assert flow.client.get(RECENT).json()["items"][0]["card"] == detail
    rd.lookup.return_value = None
    assert not flow.client.get(RECENT).json()["items"]


def test_postgrest_projection(flow):
    import httpx
    from postgrest import SyncPostgrestClient
    def capture(request):
        assert request.method == "GET"
        assert request.url.params["user_id"] == "eq." + UID
        assert request.url.params["select"] == ("source_url,evidence:card->sources,headline:card->>headline,"
                                                "daily_title:card->_edition->>title,daily_text:card->>_daily_text")
        return httpx.Response(200, json=[dict(source_url="https://a.example.org",
            evidence=[dict(url="https://b.example.org")], daily_title="标题", daily_text="body")])
    with httpx.Client(transport=httpx.MockTransport(capture)) as client:
        sb = SyncPostgrestClient("https://synthetic.invalid/rest/v1", http_client=client)
        seen = dp.DailyPostStore(sb).recent_urls(UID, NOW)
        assert seen == {"https://a.example.org", "https://b.example.org"}
        assert seen.identities == {"body", quality.key("标题")}


@pytest.mark.parametrize("case", ["short", "five_steps", "missing_required", "stale", "short_again"])
def test_research_rewrite_or_hold(flow, case):
    arrange(flow, NOW, "visual_steps", "亲子游戏")
    candidate = flow.draft
    if case == "five_steps":
        candidate["blocks"].append(dict(candidate["blocks"][-1], block_id="extra",
                                         text="这是额外的独立操作，必须保留插图。", heading="示范"))
    elif case == "missing_required":
        flow.broken = True
    else:
        for b in candidate["blocks"]:
            b["text"] = b.get("heading") or "开头"
    original = ds._search.side_effect

    async def sources(scope, query, *args, **opts):
        rows = await original(scope, query, *args, **opts)
        if "具体情境" in query and case != "stale":
            for r in rows:
                r.url += "/additional"
            if case != "short_again":
                flow.draft = chinese("visual_steps")
        return rows

    ds._search.side_effect = sources
    result = flow.client.get(HOME + "?locale=zh-CN&tz=UTC").json()
    if case in {"short", "five_steps"}:
        assert flow.writes == 2 and result["state"] == "ready"
        assert len(result["card"]["assets"]) == 4 and flow.images == 4
        assert any("additional" in s["url"] for s in result["card"]["source_index"])
    else:
        assert result["state"] == "empty" and not result["card"]
        assert flow.images == (4 if case == "missing_required" else 0)
        assert flow.writes == (2 if case == "short_again" else 1)
