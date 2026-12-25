"""Offline synthetic checks for dual-source video selection and takedowns."""

import asyncio
import json
from datetime import datetime, timezone
from io import BytesIO

import pytest

from backend.feed import daily_post as dp
from backend.feed import daily_video as dv
from backend.feed import push_policy, video_availability as va
from backend.feed import signals
from backend.nuri_core import family_store


VID_A = "abcdefghijk"
VID_B = "lmnopqrstuv"


class Response:
    status = 200

    def __init__(self, video_id):
        self.body = BytesIO(json.dumps({"provider_name": "YouTube", "type": "video",
                                        "title": "Sleep guidance", "html": f"/embed/{video_id}"}).encode())

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return None

    def read(self, size):
        return self.body.read(size)


class Opener:
    def __init__(self, video_id=VID_A, failure=False):
        self.video_id = video_id
        self.failure = failure
        self.urls = []

    def open(self, request, timeout):
        self.urls.append(request.full_url)
        assert timeout == 3
        if self.failure:
            raise OSError("removed or blocked")
        return Response(self.video_id)


def test_probe_only_contacts_fixed_youtube_endpoint_and_checks_response():
    opener = Opener()
    assert va.probe(VID_A, opener=opener)
    assert opener.urls[0].startswith("https://www.youtube.com/oembed?format=json&url=")
    assert "user" not in opener.urls[0]
    assert not va.probe(VID_B, opener=opener)  # returned iframe names a different ID
    assert not va.probe("https://other.example/a", opener=opener)
    assert not va.probe(VID_A, opener=Opener(failure=True))


def test_old_card_requires_matching_id_and_fresh_probe(monkeypatch):
    seen = []

    async def unavailable(video_id):
        seen.append(video_id)
        return False

    monkeypatch.setattr(va, "available", unavailable)
    card = {"video_id": VID_A, "source_url": dv.watch_url(VID_A)}
    assert not asyncio.run(dv.card_available(card))
    assert seen == [VID_A]
    assert not asyncio.run(dv.card_available({**card, "video_id": VID_B}))
    assert seen == [VID_A]


@pytest.mark.parametrize(
    ("mode", "catalog_rows", "playable", "expected_source", "web_calls"),
    [
        ("dual", [], {VID_B}, "online", 1),
        ("dual", [{"canonical_url": dv.watch_url(VID_A), "title_zh": "Sleep guidance",
                      "summary_zh": "For parents"}], {VID_B}, "online", 1),
        ("dual", [{"canonical_url": dv.watch_url(VID_A), "title_zh": "Sleep guidance",
                      "summary_zh": "For parents"}], {VID_A}, "reviewed", 0),
        ("reviewed", [], {VID_B}, None, 0),
        ("unavailable", [], {VID_B}, None, 0),
    ],
)
def test_dual_source_never_labels_web_as_reviewed(monkeypatch, mode, catalog_rows, playable,
                                                  expected_source, web_calls):
    counts = {"web": 0, "probe": []}
    plan = dp.Plan("profile", "sleep", query_en="sleep parents")

    async def async_value(*args, **kwargs):
        return []

    async def context(*args, **kwargs):
        return {"preferred_locale": "en"}

    async def plans(*args, **kwargs):
        return [plan]

    async def catalog():
        return catalog_rows

    async def web(*args, **kwargs):
        counts["web"] += 1
        return [dv.Candidate(VID_B, "Sleep guidance", "For parents", "en")]

    async def available(video_id):
        counts["probe"].append(video_id)
        return video_id in playable

    def pick(candidates, **kwargs):
        c = candidates[0]
        return {"candidate": c, "display_title": c.title, "channel": "",
                "speaker_kind": "educator", "relevance": 4, "expertise": 4, "score": 4.0}

    monkeypatch.setattr(dp, "has_search_budget", async_value)
    monkeypatch.setattr(signals, "load_recent_main_chat", context)
    monkeypatch.setattr(dp, "recommendation_standing", async_value)
    monkeypatch.setattr(dp, "plans_for_today", plans)
    monkeypatch.setattr(dp, "plan_age_context", lambda *_: "")
    monkeypatch.setattr(family_store, "safe_child_recommendation_context", lambda *_: {})
    monkeypatch.setattr(push_policy, "catalog", catalog)
    monkeypatch.setattr(push_policy, "catalog_mode", lambda: mode, raising=False)
    monkeypatch.setattr(push_policy, "reviewed", lambda rows, *_: rows)
    monkeypatch.setattr(push_policy, "review_ref", lambda row: "approved-ref")
    monkeypatch.setattr(dv, "find_candidates", web)
    monkeypatch.setattr(dv, "pick_video", pick)
    monkeypatch.setattr(dv, "write_key_points", lambda *_: "")
    monkeypatch.setattr(va, "available", available)

    class Store:
        def recent_urls(self, *_):
            return set()

    card, result_plan = asyncio.run(dv._generate("synthetic", [], {}, datetime.now(timezone.utc).date(),
                                                Store(), datetime.now(timezone.utc)))
    assert counts["web"] == web_calls
    assert bool(card) is bool(expected_source)
    if card:
        assert result_plan.source == expected_source
        assert result_plan.review == (("approved-ref",) if expected_source == "reviewed" else ())
    assert all(video_id in {VID_A, VID_B} for video_id in counts["probe"])


def test_history_detail_is_withheld_when_video_removed(monkeypatch):
    row = {"id": "synthetic", "day": "2026-12-25",
           "card": {"video_id": VID_A, "source_url": dv.watch_url(VID_A)}}

    async def load(*_):
        return row

    async def unavailable(*_):
        return False

    monkeypatch.setattr(dv, "_load_row", load)
    monkeypatch.setattr(dv, "row_available", unavailable)
    assert asyncio.run(dv.get_card("synthetic", "synthetic")) is None
    assert asyncio.run(dv.get_summary("synthetic", "synthetic")) is None
    assert asyncio.run(dv.marker_fields("synthetic", "dailyvideo:synthetic")) is None


def test_withdrawn_reviewed_video_is_not_in_history_even_if_link_responds(monkeypatch):
    async def reachable(*_):
        return True

    async def empty_catalog():
        return []

    monkeypatch.setattr(dv, "card_available", reachable)
    monkeypatch.setattr(push_policy, "catalog", empty_catalog)
    card = {"video_id": VID_A, "source_url": dv.watch_url(VID_A),
            "_source_kind": "reviewed", "_review_ref": "approved-ref"}
    row = {"card": card, "query": {"decision": {"review": ["approved-ref"]}}}
    assert not asyncio.run(dv.row_available(row))


def test_cached_video_failure_is_withheld_without_rewriting_old_id(monkeypatch):
    row = {"id": "old", "day": "2026-12-25", "status": "ready",
           "card": {"video_id": VID_A, "source_url": dv.watch_url(VID_A)}}

    class Store:
        def load(self, *_):
            return row

    async def unavailable(*_):
        return False

    monkeypatch.setattr(dv.runtime, "get_supabase", lambda: object())
    monkeypatch.setattr(dv, "enabled", lambda: True)
    monkeypatch.setattr(dv, "VideoStore", lambda *_: Store())
    monkeypatch.setattr(dv, "row_available", unavailable)
    result = asyncio.run(dv.get_daily_video("synthetic", "UTC",
                                          now=datetime(2026, 12, 25, tzinfo=timezone.utc)))
    assert result["state"] == "empty" and result["card"] is None
