"""Synthetic HTTP, scope, evidence and failure checks for Alpha editions."""
import asyncio
import io
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient
from PIL import Image

from backend import main, runtime
from backend.feed import daily_video as dv
from backend.feed import daily_post as dp, daily_summary as ds, editorial as ed
from backend.feed import editorial_art as art, editorial_writer as writer, push_policy as policy, push_content
from backend.nuri_core import reviewed_content

NOW = datetime(2026, 12, 25, tzinfo=timezone.utc)


def test_admin_pool_mounted_on_real_app_without_any_database_access(monkeypatch):
    monkeypatch.setenv("VERCEL_GIT_COMMIT_REF", "Testing-Backend-Alpha")
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(runtime, "get_supabase", lambda: pytest.fail("unexpected database call"))
    monkeypatch.setattr(main, "ADMIN_KEY", "fixture-key")
    client = TestClient(main.app)
    url = "/admin/content-pool"
    assert client.get(url).status_code == 403
    client.headers["x-admin-key"] = "fixture-key"
    assert client.get(url).json()["mode"] == "preview_only"
    assert client.post(url).status_code == client.post(url + "/review").status_code == 409
    monkeypatch.setenv("VERCEL_GIT_COMMIT_REF", "main")
    assert client.get(url).status_code == 404


def image(color, slot="step"):
    buf = io.BytesIO()
    Image.new("RGB", (768, 512), color).save(buf, "JPEG")
    return art._encode(buf.getvalue(), slot)


@pytest.fixture
def editorial(monkeypatch):
    plan = dp.Plan("profile", "Language", query_en="language play",
                   age_months=14, need_id="language", shared_search=True, decision={"personal": True})
    def source(n):
        return ds.Source(f"https://pub{n}.example.org/guide", "web", f"Publisher {n}",
                         f"Language play {n}", "Read a story together and pause for a response. " * 3, "en")
    web = AsyncMock(return_value=[source(1), source(2)])
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(ds, "find_sources", web)
    monkeypatch.setattr(ed, "_choose", AsyncMock(return_value=[0, 1]))
    monkeypatch.setattr(art, "illustrate", AsyncMock(side_effect=[image("blue"), image("yellow")]))
    draft = dict(title="Talking together", summary="Try shared reading.", podcast_script="Pause and listen.",
                 blocks=[dict(block_id=f"step{n}", kind="step", text=f"Read and pause {n}",
                              source_indices=[n], image_required=True) for n in (0, 1)])
    monkeypatch.setattr(writer, "write_edition", AsyncMock(return_value=draft))
    def compile(rows=None):
        return asyncio.run(ed.compile_card(plan, rows, "en", set(), [], NOW, allow_web=True, template="U1"))
    return SimpleNamespace(**locals())


def test_links_and_images_follow_source_not_array_position(editorial):
    card = editorial.compile()
    assert editorial.plan.source == "search"
    row = {"id": "abc", "day": NOW.date(), "card": card}
    def read():
        return dp.public_card(row, audience="parent", nickname="")
    first = read()
    card["_edition"]["art"].reverse()
    assert first == read() == push_content.enrich("daily_post", first)
    assert "_edition" not in first and "data" not in first["assets"][0]
    assert len(first["citations"]) == 2 and first["assets"][0]["requires_auth"]
    assert first["assets"][1]["asset_id"] == first["blocks"][1]["asset_ids"][0]
    assert first["blocks"][0]["source_ids"] == [first["source_index"][0]["source_id"]]
    assert first["blocks"][1]["citation_ids"] == [first["citations"][1]["citation_id"]]
    card["_edition"]["podcast_script"] = "New narration."
    assert read()["content_version"] != first["content_version"]
    card["_edition"]["art"].pop()
    with pytest.raises(HTTPException):
        read()


def test_http_asset_owner_and_no_public_blobs(editorial, monkeypatch):
    row = dict(status="ready", id="article", day=NOW.date(), card=editorial.compile())
    monkeypatch.setattr(runtime, "get_supabase", lambda: object())
    monkeypatch.setattr(dp.DailyPostStore, "load_by_id",
                        lambda self, uid, rid: row if uid == "first" and rid == "article" else None)
    monkeypatch.setattr(dp.family_store, "load_parent_profile", AsyncMock(return_value={}))
    app = main.app
    client = TestClient(app)
    old = dict(app.dependency_overrides)
    try:
        app.dependency_overrides[main._req_uid] = lambda: "first"
        x = client.get("/api/feed/daily-post/article")
        assert x.status_code == 200
        card = x.json()["card"]
        path = ed.urlsplit(card["assets"][0]["url"]).path
        r = client.get(path)
        assert r.status_code == 200 and r.headers["content-type"] == "image/jpeg"
        assert "no-store" in r.headers["cache-control"]
        assert Image.open(io.BytesIO(r.content)).size == (678, 452)
        assert client.get(path + "x").status_code == 404
        app.dependency_overrides[main._req_uid] = lambda: "second"
        assert client.get(path).status_code == 404
        assert client.get("/api/feed/daily-post/article").status_code == 404
    finally:
        app.dependency_overrides.clear()
        app.dependency_overrides.update(old)


def test_dual_is_read_only_and_preserves_strict(editorial, monkeypatch):
    e = editorial
    item = dict(canonical_url=e.source(1).url, title_zh="Shared guide", summary_zh=e.source(1).text,
                content_id="book", review_id=41, version_no=3)
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    monkeypatch.setattr(ed.reader_delivery, "enabled", lambda: False)
    monkeypatch.setattr(policy, "reviewed", lambda *args: [item])
    monkeypatch.delenv("NURI_PUSH_CATALOG", raising=False)
    assert e.compile([item]) is None and not e.web.called
    monkeypatch.setenv("NURI_PUSH_CATALOG", "dual")
    result = e.compile([item])
    assert e.plan.source == "mixed" and e.plan.review == (policy.review_ref(item),)
    assert [s["origin"] for s in result["sources"]] == ["curated", "web"]


def test_no_image_no_delivery(editorial, monkeypatch):
    monkeypatch.setattr(art, "illustrate", AsyncMock(return_value=None))
    assert editorial.compile() is None


@pytest.mark.parametrize("need,style,expected", [
    ("play", "", "U1"), ("meals", "quick", "U1"), ("first_words", "", "U2"),
    ("daycare", "", "U2"), ("family_roles", "", "U2"), ("dad_bonding", "brief", "U1"),
])
def test_reader_template_matches_need(need, style, expected):
    assert ed.reader_template(SimpleNamespace(need_id=need, style=style)) == expected


def test_preview_summary_resolves_all_sources_even_when_source_versions_match():
    from backend.scripts.preview_editorial import preview_app

    card = TestClient(preview_app()).get("/api/feed/daily-post/demo-u2").json()["card"]
    references = {r["citation_id"]: r for r in card["citations"]}
    assert len(references) == len(card["citations"])
    summary = card["blocks"][-1]
    assert summary["kind"] == "summary"
    resolved = [references[key] for key in summary["citation_ids"]]
    assert len(resolved) == 3 and [r["source_id"] for r in resolved] == summary["source_ids"]
    assert {r["url"] for r in resolved} == {s["url"] for s in card["source_index"]}


def test_duplicate_art_cannot_shadow_another_asset(editorial):
    card = editorial.compile()
    images = card["_edition"]["art"]
    images.append(dict(images[0]))
    with pytest.raises(HTTPException) as err:
        dp.public_card(dict(id="dup", day=NOW.date(), card=card), audience="parent", nickname="")
    assert err.value.status_code == 409


def test_unfulfillable_slot_stops_before_image_generation(editorial):
    editorial.draft["blocks"].append(dict(block_id="bad", kind="caution", image_required=True,
                                           text="Check this first", source_indices=[0]))
    assert editorial.compile() is None
    art.illustrate.assert_not_awaited()


def test_video_draft_checked_separately_from_family_suitability(editorial, monkeypatch):
    seen = []
    monkeypatch.setattr(ed.execution_trace, "emit", lambda *a, **kw: seen.append((a, kw)))
    plan = editorial.plan
    card = dict(title="Reading", source_url=dv.watch_url("abcdef01234"), description="sample" * 12)
    editorial.draft.update(summary="Read.", blocks=[dict(kind="guide", text="Only for 2-4 months")])
    monkeypatch.setattr(policy, "fits", lambda text, months: False)
    assert not asyncio.run(dv._write_guide(card, plan, "en"))
    assert seen[-1] == (("视频导读适配", "skip"), {"reason": "适龄检查未通过"})
    assert not policy.eligible_text(plan, "Only for 2-4 months")
    assert "months" not in repr(seen) and card["source_url"] not in repr(seen)


def test_video_guide_metadata_only_and_same_edition_on_home_and_detail(editorial, monkeypatch):
    plan = editorial.plan
    plan.concern = "private family text"
    video = "abcdef01234"
    card = dict(id="v", video_id=video, title="Reading together", source_url=dv.watch_url(video),
                description="Read together and pause to listen. " * 3, locale="en")
    editorial.draft.update(summary="Share a story.", blocks=[dict(kind="guide", text="Read and pause.")])
    assert asyncio.run(dv._write_guide(card, plan, "en"))
    assert "private family text" not in repr(writer.write_edition.call_args)
    assert writer.write_edition.await_count == 1
    monkeypatch.setattr(dv, "get_daily_video", AsyncMock(return_value={"state": "ready", "card": card}))
    monkeypatch.setattr(dv, "get_card", AsyncMock(return_value=card))
    home = asyncio.run(main.get_daily_video(uid="fixture"))["card"]
    detail = asyncio.run(main.get_daily_video_by_id("v", uid="fixture"))["card"]
    assert detail == home and home["push_template"] == "U4"
    assert [b["kind"] for b in home["blocks"]] == ["guide", "summary"]
    assert {c["scope"] for c in home["citations"]} == {"description"}
    assert home["thumbnail_url"] == dv.thumbnail_url(video)
    assert len({c["citation_id"] for c in home["citations"]}) == 2
    assert push_content.enrich("daily_video", dict(card, summary="Different."))["content_version"] != home["content_version"]


def test_chapter_headings_spoken_once(editorial, monkeypatch):
    monkeypatch.setattr(art, "illustrate", AsyncMock(return_value=image("blue", "chapter")))
    e = editorial
    chapter = dict(kind="section", chapter_id="language", chapter_title="Language", source_indices=[0])
    e.draft["blocks"] = [
        dict(chapter, block_id="one", text="Read together."),
        dict(chapter, block_id="two", text="Pause and listen."),
        dict(block_id="end", kind="summary", text="Try this daily.", source_indices=[1]),
    ]
    card = asyncio.run(ed.compile_card(e.plan, None, "en", set(), [], NOW, allow_web=True, template="U2"))
    result = dp.public_card(dict(id="u2", day=NOW.date(), card=card), audience="parent", nickname="")
    assert result["read_aloud_text"].splitlines() == [
        "Talking together", "Language", "Read together.", "Pause and listen.", "Try this daily."]
    assert result["subtype"] == "synthesis" and len(result["assets"]) == 1


def test_no_unrelated_content_with_empty_pool(editorial, monkeypatch):
    monkeypatch.setattr(ed, "_choose", AsyncMock(return_value=[]))
    assert editorial.compile() is None and not writer.write_edition.called


def test_unconfigured_reviewed_is_not_search(editorial, monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_ENABLED", "1")
    assert policy.catalog_mode() == "unavailable"
    assert asyncio.run(policy.catalog()) == []


def test_wrong_version_or_script_never_reaches_voice_provider(editorial, monkeypatch):
    card = dp.public_card(dict(id="post", day=NOW.date(), card=editorial.compile()), audience="parent", nickname="")
    read = AsyncMock(return_value=card)
    monkeypatch.setattr(dp, "get_card", read)
    render = AsyncMock(return_value=b"wav")
    monkeypatch.setattr(main, "_render_voice_piece", render)
    args = dict(locale="en", ai_consent_version=main.community.NURI_AI_CONSENT_VERSION,
                part=0, daily_post_id="post", text=card["podcast_script"], narration_mode="podcast",
                content_version=card["content_version"])
    for wrong in ({"content_version": "old"}, {"text": "unrelated"}, {"locale": "zh-CN"}):
        with pytest.raises(HTTPException) as error:
            asyncio.run(main.read_push_narration(main.PushNarrationRequest(**(args | wrong)), "owner"))
        assert error.value.status_code == 409
    assert not render.called
    assert asyncio.run(main.read_push_narration(main.PushNarrationRequest(**args), "owner")).body == b"wav"
    read.assert_awaited_with("owner", "post")


def test_simulator_fixture_only():
    from backend.scripts.preview_editorial import preview_app
    client = TestClient(preview_app())
    for key, count in (("u1", 2), ("u2", 3)):
        card = client.get("/api/feed/daily-post/demo-" + key).json()["card"]
        assert card["preview"] and not card["publishable"]
        assert len(card["source_index"]) == count
        assert len(card["assets"]) == 4
        for asset in card["assets"]:
            assert client.get(asset["url"]).status_code == 404
            assert client.get(asset["url"], headers={"X-Fixture": "owner"}).status_code == 200
    assert card["blocks"][-1]["kind"] == "summary" and len(card["blocks"][-1]["citation_ids"]) == 3
