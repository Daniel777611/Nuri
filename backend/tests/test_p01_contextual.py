"""P01: isolated publication grants and fake providers. Nothing in this file is shipped content."""
import asyncio
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

import pytest

from backend import main, runtime
from backend.feed import editorial_art as art, public_selection as shelf, public_topics, push_policy
from backend.feed import daily_video, daily_post, editorial
from backend.feed.push_content import digest
from backend.tests.test_daily_editorial_http import flow, home, HOME, UID
from backend.tests.test_editorial_pipeline import image

TOPICS = "/api/feed/hot-topics"
NOW = datetime.now(timezone.utc)


def grant(url, version):
    return dict(status="available", review_status="approved", display_allowed=True,
                public_display_allowed=True, rights_ref="private-grant", approval_ref="private-review",
                source_url=url, version=version, reviewed_at=NOW - timedelta(hours=1),
                valid_until=NOW + timedelta(days=1))


def artwork(url, version, slot, context, source="original"):
    return dict(**grant(url, version), context=context, slot=slot, alt="Only a fixture", credit="Author",
                url="https://public.example.org/" + digest(url, slot) + ".jpg",
                origin=source, license="licensed" if source == "original" else "nuri_generated")


@pytest.fixture
def catalog(monkeypatch):
    rows, assets = [], []
    for group in ("card", "topic"):
        for t in ("U1", "U2", "U3", "U4", "U6"):
            for i in range(2):
                marker = f"{group}-{t}-{i}"
                url = ("https://public.example.org/" + marker if t != "U4" else
                       daily_video.watch_url(("A" if group == "card" else "B") + "123456789" + str(i)))
                row = dict(**grant(url, "1"), locale="zh-CN", audience="general", risk_level="low",
                           placement=group, template=t, title=marker, summary="说明", publisher="甲",
                           verification_ref="private-check", verified_at=NOW - timedelta(hours=2))
                if t == "U6":
                    row.update(starts_at=NOW + timedelta(hours=2), ends_at=NOW + timedelta(hours=3),
                               online=True, registration_open=True)
                rows.append(row)
                assets.append(artwork(url, "1", "cover" if group == "card" else "topic",
                                      digest("zh-CN", t, marker, "说明"), "original" if i else "ai_generated"))
    monkeypatch.setattr(shelf, "RELEASES", tuple(rows))
    monkeypatch.setattr(shelf, "ARTWORK", tuple(assets))
    monkeypatch.setattr(shelf.video_availability, "available", AsyncMock(return_value=True))
    monkeypatch.setattr(public_topics, "LEARNING_CONTENT_BY_ID", {})
    monkeypatch.setattr(push_policy, "catalog", AsyncMock(side_effect=AssertionError("No private library")))
    return rows, assets


@pytest.mark.parametrize("category,n", [("all", 10), ("articles", 4), ("podcasts", 2),
                                         ("videos", 2), ("activities", 2)])
def test_anonymous_rows_illustrated(flow, catalog, category, n, monkeypatch):
    monkeypatch.setattr(runtime, "get_supabase", lambda: pytest.fail("private DB"))
    path = TOPICS + "?category=" + category
    result = flow.client.get(path).json()
    assert result == flow.client.get(path).json()
    assert "private-" not in repr(result)
    assert result["state"] == "ready" and result["contract"] == "p01-v1"
    assert len(result["cards"]) == len(result["items"]) == n
    rows = result["cards"] + result["items"]
    assert len({r["source_url"] for r in rows}) == 2*n
    assert len({r["thumbnail_url"] for r in rows}) == 2*n
    assert {r["cover"]["generated"] for r in rows} == {True, False}
    for r in rows:
        assert r["cover"]["cache_key"] != r["thumbnail"]["cache_key"]
        assert r["cover"]["display_allowed"] and not r["cover"]["requires_auth"]
        assert r["category"] == category or category == "all"
    if category == "all":
        assert len({r["category"] for r in result["cards"][:4]}) == 4
    assert flow.images == flow.writes == 0
    assert flow.client.get(path + "&locale=en").json()["state"] == "empty"
    push_policy.catalog.assert_not_called()


def test_release_gates(flow, catalog, monkeypatch):
    rows, assets = catalog
    for row in rows:
        if row["template"] == "U6":
            row.update(ends_at=NOW - timedelta(minutes=1))
        elif row["template"] == "U3":
            row["public_display_allowed"] = False
        elif row["template"] == "U2":
            row["review_status"] = "pending"
    shelf.video_availability.available.return_value = False
    for i in (0, 10):
        assets[i]["license"] = "link_only"
        assets[i+1]["version"] = "2"
    response = flow.client.get(TOPICS).json()
    assert response["cards"] == response["items"] == []
    rows[0]["visual_required"] = False
    item, = flow.client.get(TOPICS).json()["cards"]
    assert not item["cover"] and not item["image_url"]
    rows[0]["withdrawn"] = True
    assert flow.client.get(TOPICS).json()["state"] == "empty"
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    assert flow.client.get(TOPICS).status_code == 404


def test_bound_private_cover_and_distinct_cache(flow, monkeypatch):
    card = home(flow, "experience", True)["card"]
    assert card["art_contract"] == "context-v2"
    cover, thumb = card["cover"], card["thumbnail"]
    assert cover["asset_id"] == thumb["asset_id"] == card["cover_asset_id"]
    assert cover["requires_auth"] and cover["generated"] and cover["role"] == "intro_illustration"
    assert not card["thumbnail_url"] and not card["image_url"]
    assert len({v["cache_key"] for v in (cover, thumb, card["assets"][0])}) == 3
    path = editorial.urlsplit(cover["url"]).path
    assert "no-store" in flow.client.get(path).headers["cache-control"]
    assert flow.client.get(HOME + "/" + card["id"]).json()["card"] == card
    assert flow.images == 1
    row = flow.db.tables[daily_post.TABLE][0]["card"]
    row["_edition"]["blocks"][3]["text"] = "A different article."
    assert flow.client.get(path).status_code == 404
    assert flow.client.get(HOME + "/" + card["id"]).status_code == 409
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "different")
    assert flow.client.get(path).status_code == 404


def test_each_step_gets_context_not_promoted_to_cover(flow, monkeypatch):
    original = art.illustrate
    recorded = AsyncMock(side_effect=original)
    monkeypatch.setattr(art, "illustrate", recorded)
    card = home(flow, "visual_steps")["card"]
    assert not card["cover"] and not card["thumbnail"] and card["cover_asset_id"] is None
    assert len(card["assets"]) == recorded.await_count == 4
    for call, step in zip(recorded.await_args_list, card["blocks"][1:]):
        text, slot = call.args
        assert slot == "step" and card["title"] in text and card["summary"] in text
        assert step["text"] in text and "Focus: " + step["heading"] in text
        assert "PrivateName" not in text and UID not in text


def test_licensed_cover_wins_and_revocation_is_checked(flow, monkeypatch):
    card = home(flow, "experience", True)["card"]
    raw = flow.db.tables[daily_post.TABLE][0]["card"]
    ed = raw["_edition"]
    b = ed["blocks"][0]
    context = art.art_context(ed, b, "intro")
    source, version = ed["art_sources"][b["source_indices"][0]]
    photo = artwork(source, version, "intro", context)
    monkeypatch.setattr(shelf, "ARTWORK", (photo,))
    ed["art"] = asyncio.run(art.attach(ed["blocks"], ed["template"], title=ed["title"], edition=ed))
    assert flow.images == 1
    path = HOME + "/" + card["id"]
    read = flow.client.get(path).json()["card"]
    cover = read["cover"]
    assert cover["role"] == "cover" and cover["source_id"] in read["blocks"][0]["source_ids"]
    assert not cover["generated"] and cover["license"] == "licensed"
    assert cover["credit"] == "Author" and cover["source_url"] == source
    assert "private-grant" not in repr(read)
    assert card["content_version"] != read["content_version"]
    assert not editorial.valid_edition(ed, [dict(s, source_version="stale") for s in raw["sources"]])
    photo["public_display_allowed"] = False
    assert flow.client.get(path).status_code == 409


def test_render_coalesces_only_same_owner_and_context(monkeypatch):
    fake = AsyncMock(return_value=image("blue", "chapter"))
    monkeypatch.setattr(art, "illustrate", fake)

    async def same():
        await asyncio.gather(*(art._once(owner, k, "text", "chapter") for owner, k in [
            ("a", "1"), ("a", "1"), ("a", "2"), ("b", "1")]))
    asyncio.run(same())
    assert fake.await_count == 3 and not art._inflight


def test_config_and_no_raw_override(flow, monkeypatch):
    monkeypatch.delenv("NURI_PUSH_ILLUSTRATOR", raising=False)
    assert art.public_model() == "gpt-image-1-mini"
    monkeypatch.setenv("NURI_PUSH_ILLUSTRATOR", "example:must-not-display")
    assert art.public_model() == "custom"
    monkeypatch.setenv("NURI_PUSH_ILLUSTRATOR", "")
    assert art.public_model() == "off"
    assert home(flow, "visual_steps")["state"] == "empty"
    assert not flow.images


def test_guide_matches_entire_public_edition(catalog):
    from backend.feed.alpha_shelf import label_resource
    row = catalog[0][0]
    article = dict(kind="article", title=row["title"], description=row["summary"], url=row["source_url"])
    card = dict(resources=[article], preferred_locale="zh-CN")
    label_resource(card)
    assert card["cover"]["source_url"] == article["url"]
    assert not shelf.guide_art(dict(article, description="another edition"), "zh-CN")
    assert not shelf.guide_art(article, "en")
    assert not shelf.guide_art(dict(article, url=article["url"] + "/other"), "zh-CN")
    row["valid_until"] = NOW - timedelta(seconds=1)
    assert not shelf.guide_art(article, "zh-CN")


def test_public_cross_section_dedup_and_denials(flow, catalog, monkeypatch):
    rows, assets = catalog
    # Same URL, separate topic grant: the card wins.
    rows[10]["source_url"] = assets[10]["source_url"] = rows[0]["source_url"]
    assets[11]["url"] = assets[1]["url"]
    for index, change in enumerate([dict(preview=True), dict(requires_auth=True),
                                    dict(rights_ref=""), dict(approval_ref="")], start=2):
        assets[index].update(change)
    resp = flow.client.get(TOPICS)
    assert "no-store" in resp.headers["cache-control"]
    result = resp.json()
    assert len(result["cards"]) == 6 and len(result["items"]) == 8
    assert not shelf.usable_url("https://example.org/api/feed/daily-post/id/assets/asset")
    assert not shelf.usable_url("https://example.org/media?token=private")
    assert not shelf.usable_url("https://www.youtube.com/watch?v=AAAAAAAAAAA&private=")
    assert not shelf.usable_url("http://example.org/")
    monkeypatch.setattr(shelf, "RELEASES", ())
    assert flow.client.get(TOPICS).json()["state"] == "empty"
